// StandaloneMCPBackend+Discovery.swift
// AfterTalkMCP
//
// AppleTalk zones (`talk_zones`), unified discovery (`talk_discover`: NBP + Bonjour +
// SLP + Saved Servers + P2P peers), L2/L3/L7 target probing (`talk_probe`: NBP/AARP +
// AEP ping + TCP/AppleTalk AFP FPGetSrvrInfo + optional TimeLord/SNTP check),
// network time client queries (`time_query`), and topology snapshots.

#if !os(WASI)
import Foundation
public import MCP
import AppleTalkCore
import AFPProtocol
import AFPSession
import AfterTalkClient
import TimeServer
import Shared

extension StandaloneMCPBackend {

    // MARK: - AppleTalk Zones & Discovery

    public func listZones(transport: TransportSpec?, localOnly: Bool, timeoutSeconds: Double) async throws -> Value {
        let tx = try resolveAppleTalkTransport(transport)
        let opened = try await openDatagramIO(transport: tx, replySocket: 0x20)
        do {
            let probeMs = max(250, Int((timeoutSeconds * 350.0).rounded()))
            let queryMs = max(600, Int((timeoutSeconds * 650.0).rounded()))
            let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: opened.interface,
                io: opened.io,
                replySocket: 0x20,
                fetchZoneList: true,
                localOnlyZones: localOnly,
                probeTimeout: .milliseconds(probeMs),
                queryTimeout: .milliseconds(queryMs)
            )
            await opened.io.close()

            let routerVal: Value
            if let r = discovery.router {
                routerVal = .object([
                    "address": .string("\(r.address.network).\(r.address.node)"),
                    "is_extended": .bool(r.isExtended),
                    "network_start": .int(Int(r.networkRange.start)),
                    "network_end": .int(Int(r.networkRange.end)),
                ])
            } else {
                routerVal = .null
            }

            return .object([
                "interface": .string(opened.interface),
                "local_address": .string("\(localAddr.network).\(localAddr.node)"),
                "router": routerVal,
                "my_zone": discovery.myZone.map { .string($0) } ?? .null,
                "zones": .array(discovery.zones.map { .string($0) }),
            ])
        } catch {
            await opened.io.close()
            throw error
        }
    }

    public func discoverNetwork(
        transport: TransportSpec?,
        nbpObject: String?,
        nbpType: String?,
        zone: String?,
        probeAFP: Bool,
        groupByMachine: Bool,
        timeoutSeconds: Double,
        gamesOnly: Bool = false
    ) async throws -> Value {
        let lowerType = transport?.type?.lowercased()
        let timeoutDur = Duration.milliseconds(max(250, Int((timeoutSeconds * 1000.0).rounded())))

        var nbpEntities: [Value] = []
        var gameLobbies: [Value] = []
        var zones: [String] = []
        var bonjourList: [Value] = []
        var slpList: [Value] = []
        var p2pPeers: [Value] = []

        // 1. Bonjour (_afpovertcp._tcp)
        if !gamesOnly && (lowerType == nil || lowerType == "bonjour" || lowerType == "tcp") {
            let found = await AFPServerProber.discoverBonjour(timeout: min(timeoutDur, .seconds(2)), probeServers: probeAFP)
            bonjourList = found.map { MCPValueCodec.encodeValue($0) }
        }

        // 2. SLP (UDP 427)
        if !gamesOnly && (lowerType == nil || lowerType == "slp" || lowerType == "tcp") {
            if let found = try? await AFPServerProber.discoverSLP(timeout: min(timeoutDur, .seconds(2))) {
                slpList = found.map { srv in
                    .object([
                        "name": .string(srv.name),
                        "host": .string(srv.host),
                        "port": .int(Int(srv.port)),
                        "url": .string(srv.url),
                        "scope": .string(srv.scope),
                    ])
                }
            }
        }

        // 3. Serverless P2P peers (trusted & public directory peers)
        if lowerType == nil || lowerType == "p2p" {
            if let mgr = try? ensureP2PManager() {
                let snap = await mgr.snapshot()
                for peer in snap.trustedPeers {
                    let connState = snap.connectionStates[peer.peerID].map { "\($0)" } ?? "offline"
                    p2pPeers.append(.object([
                        "peer_id": .string(peer.peerID),
                        "fingerprint": .string(peer.fingerprint),
                        "display_name": .string(peer.displayName),
                        "zone": .string(peer.zoneName),
                        "state": .string(connState),
                        "trusted": .bool(true),
                    ]))
                }
                for dirPeer in snap.directoryPeers where !snap.trustedPeers.contains(where: { $0.peerID == dirPeer.peerID }) {
                    p2pPeers.append(.object([
                        "peer_id": .string(dirPeer.peerID),
                        "fingerprint": .string(dirPeer.fingerprint),
                        "display_name": .string(dirPeer.displayName),
                        "zone": .string(dirPeer.zoneName),
                        "is_public": .bool(dirPeer.isPublicOpen),
                        "trusted": .bool(false),
                    ]))
                }
            }
        }

        // 4. AppleTalk NBP / InterPoll
        if lowerType != "bonjour" && lowerType != "slp" && lowerType != "tcp" && lowerType != "p2p" {
            if let tx = try? resolveAppleTalkTransport(transport),
               let opened = try? await openDatagramIO(transport: tx, replySocket: 0x20) {
                do {
                    let effectiveType = gamesOnly ? "=" : (nbpType ?? "AFPServer")
                    let effectiveObject = nbpObject ?? "="
                    let effectiveAllZones = (zone == "*") || (gamesOnly && zone == nil)
                    let (_, inspection) = try await AppleTalkZoneDiscovery.inspectNetwork(
                        interface: opened.interface,
                        io: opened.io,
                        replySocket: 0x20,
                        object: effectiveObject,
                        type: effectiveType,
                        targetZone: zone == "*" ? nil : zone,
                        queryAllZones: effectiveAllZones,
                        probeTimeout: .milliseconds(350),
                        queryTimeout: timeoutDur,
                        lookupTimeout: timeoutDur
                    )
                    await opened.io.close()
                    zones = inspection.zones
                    var entityValues: [Value] = []
                    let filteredEntities = gamesOnly
                        ? inspection.entities.filter(\.isGameLobby)
                        : inspection.entities
                    for entity in filteredEntities {
                        let addrStr = "\(entity.network).\(entity.node).\(entity.socket)"
                        entityValues.append(.object([
                            "object": .string(entity.object),
                            "type": .string(entity.type),
                            "category": .string(entity.category.rawValue),
                            "zone": .string(entity.zone),
                            "address": .string(addrStr),
                            "network": .int(Int(entity.network)),
                            "node": .int(Int(entity.node)),
                            "socket": .int(Int(entity.socket)),
                        ]))
                        if entity.isGameLobby {
                            gameLobbies.append(.object([
                                "game_title": .string(entity.friendlyTypeName),
                                "lobby_name": .string(entity.object),
                                "nbp_type": .string(entity.type),
                                "zone": .string(entity.zone),
                                "address": .string(addrStr),
                                "network": .int(Int(entity.network)),
                                "node": .int(Int(entity.node)),
                                "socket": .int(Int(entity.socket)),
                            ]))
                        }
                    }
                    nbpEntities = entityValues
                } catch {
                    await opened.io.close()
                    if lowerType != nil { throw error }
                }
            }
        }

        let saved = loadSavedServersSafe()
        var result: [String: Value] = [
            "zones": .array(zones.map { .string($0) }),
            "nbp_entities": .array(nbpEntities),
            "game_lobbies": .array(gameLobbies),
            "bonjour_servers": .array(bonjourList),
            "slp_servers": .array(slpList),
            "p2p_peers": .array(p2pPeers),
            "saved_servers_count": .int(saved.count),
        ]

        if groupByMachine {
            var machines: [String: [String: Value]] = [:]
            for ent in nbpEntities {
                guard let obj = ent.objectValue,
                      let name = obj["object"]?.stringValue,
                      let type = obj["type"]?.stringValue,
                      let addr = obj["address"]?.stringValue else { continue }
                let key = name.lowercased()
                var card = machines[key] ?? [
                    "name": .string(name),
                    "zone": obj["zone"] ?? .string("*"),
                    "appletalk_endpoints": .array([]),
                    "capabilities": .array([]),
                ]
                var eps = card["appletalk_endpoints"]?.arrayValue ?? []
                eps.append(.object(["type": .string(type), "address": .string(addr)]))
                card["appletalk_endpoints"] = .array(eps)
                var caps = Set(card["capabilities"]?.arrayValue?.compactMap(\.stringValue) ?? [])
                caps.insert(type)
                card["capabilities"] = .array(caps.sorted().map { .string($0) })
                card["has_saved_credentials"] = .bool(saved.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame })
                machines[key] = card
            }
            for s in saved {
                let key = s.name.lowercased()
                if machines[key] == nil {
                    machines[key] = [
                        "name": .string(s.name),
                        "saved_server_key": .string(s.key),
                        "transport": .string(s.transportType),
                        "host": .string(s.host),
                        "port": .int(Int(s.port)),
                        "has_saved_credentials": .bool(!s.password.isEmpty || s.isGuest),
                        "capabilities": .array([.string("AFPServer")]),
                    ]
                }
            }
            result["machines"] = .array(machines.values.sorted {
                ($0["name"]?.stringValue ?? "") < ($1["name"]?.stringValue ?? "")
            }.map { .object($0) })
        }

        let summary = Value.object(result)
        lastDiscoverySummary = summary
        await eventBus.notifyResourceUpdated("aftertalk://network/topology")
        return summary
    }

    public func probeTarget(
        target: String,
        transport: TransportSpec?,
        checks: [String]?,
        pingCount: Int,
        payloadSize: Int
    ) async throws -> Value {
        let wanted = Set((checks ?? ["resolve", "ping", "afp", "session"]).map { $0.lowercased() })
        var out: [String: Value] = ["target": .string(target)]

        // Check active sessions first
        if wanted.contains("session"), let managed = sessions[target] {
            let connected = await managed.session.isConnected
            let loggedIn = await managed.session.isLoggedIn
            out["session"] = .object([
                "session_id": .string(managed.id),
                "server_name": .string(managed.serverName),
                "is_connected": .bool(connected),
                "is_logged_in": .bool(loggedIn),
                "open_volumes": .array(managed.openVolumes.sorted().map { .string($0) }),
            ])
        }

        let savedMatch = loadSavedServersSafe().first {
            $0.name.caseInsensitiveCompare(target) == .orderedSame || $0.key == target
        }

        let effectiveHost = savedMatch?.host ?? transport?.host ?? target
        let effectivePort = savedMatch?.port ?? transport?.port ?? 548
        let inferredMode = transport?.type?.lowercased()
            ?? savedMatch?.transportType.lowercased()
            ?? NetworkInterfaces.detectTransport(from: effectiveHost)

        if inferredMode == "tcp" {
            if wanted.contains("afp") {
                do {
                    let probe = try await AFPServerProber.probeTCP(host: effectiveHost, port: effectivePort)
                    out["afp"] = MCPValueCodec.encodeValue(probe)
                    out["reachable"] = .bool(true)
                } catch {
                    out["afp_error"] = .string(error.localizedDescription)
                    out["reachable"] = .bool(false)
                }
            }
            if wanted.contains("time") {
                if let timeVal = try? await queryTime(
                    protocolMode: "sntp",
                    target: effectiveHost,
                    transport: nil,
                    zone: nil,
                    port: SNTPConstants.defaultPort,
                    ntpVersion: 4,
                    localTime: false,
                    timeoutSeconds: 2.0
                ) {
                    out["time"] = timeVal
                }
            }
            return .object(out)
        }

        // AppleTalk target: resolve NBP/AARP + optional AEP ping + optional unauthenticated AFP FPGetSrvrInfo
        var txSpec = transport ?? TransportSpec(type: inferredMode, host: effectiveHost)
        if txSpec.interface == nil, let iface = savedMatch?.interface {
            txSpec.interface = iface
        }
        let tx = try resolveAppleTalkTransport(txSpec)
        let opened = try await openDatagramIO(transport: tx, replySocket: 0x20)
        do {
            let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: opened.interface,
                io: opened.io,
                replySocket: 0x20,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )

            var resolvedAddr: AppleTalkAddress?
            if let direct = try? AddressParser.parseAddress(effectiveHost) {
                resolvedAddr = direct
            } else if wanted.contains("resolve") || wanted.contains("ping") || wanted.contains("afp") {
                let parsed = NBPNameParser.parse(effectiveHost)
                let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                    io: opened.io,
                    localAddress: localAddr,
                    replySocket: 0x20,
                    router: discovery.router,
                    object: parsed.object,
                    type: parsed.type,
                    zone: parsed.zone,
                    timeout: .seconds(3),
                    retryInterval: .seconds(1)
                )
                if let first = tuples.first {
                    resolvedAddr = AppleTalkAddress(network: first.network, node: first.node, socket: first.socket)
                    out["nbp"] = .object([
                        "object": .string(first.object),
                        "type": .string(first.type),
                        "zone": .string(first.zone),
                        "address": .string("\(first.network).\(first.node).\(first.socket)"),
                    ])
                }
            }

            if let addr = resolvedAddr {
                out["appletalk_address"] = .string("\(addr.network).\(addr.node).\(addr.socket)")
                if wanted.contains("resolve"), let localEther = opened.localEtherTalk {
                    if let mac = try? await localEther.resolveMACAddress(for: addr, timeoutSeconds: 2.0) {
                        out["mac_address"] = .string(mac)
                    }
                }
                if wanted.contains("ping") {
                    let pingClient = AEPPingClient(io: opened.io)
                    let pingCfg = AEPPingConfiguration(
                        count: pingCount,
                        interval: .milliseconds(250),
                        timeout: .seconds(2),
                        payloadSize: payloadSize,
                        sourceSocket: 0x20
                    )
                    let pingTarget = AppleTalkAddress(
                        network: addr.network,
                        node: addr.node,
                        socket: AEPConstants.echoerSocket
                    )
                    let pingRes = try await pingClient.ping(target: pingTarget, configuration: pingCfg)
                    let stats = pingRes.statistics
                    let gameLatency = NetworkMapGameLatencyMetrics.compute(from: pingRes.replies)
                    func msValue(_ dur: Duration?) -> Value {
                        guard let dur else { return .null }
                        let c = dur.components
                        return .double(Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1e15)
                    }
                    var pingObj: [String: Value] = [
                        "transmitted": .int(stats.transmitted),
                        "received": .int(stats.received),
                        "loss_percent": .double(stats.packetLossPercent),
                        "min_ms": msValue(stats.minRTT),
                        "avg_ms": msValue(stats.avgRTT),
                        "max_ms": msValue(stats.maxRTT),
                    ]
                    if let gl = gameLatency {
                        pingObj["jitter_ms"] = .double((gl.jitterMs * 100.0).rounded() / 100.0)
                        pingObj["lockstep_stall_risk"] = .bool(gl.isLockstepStallRisk)
                    }
                    out["ping"] = .object(pingObj)
                    out["reachable"] = .bool(stats.received > 0)
                }
            } else {
                out["reachable"] = .bool(false)
            }
            await opened.io.close()

            // Unauthenticated AppleTalk AFP FPGetSrvrInfo probe (ASP GetStatus) when requested
            if wanted.contains("afp"), let addr = resolvedAddr {
                do {
                    let factory = try makeServiceFactory(
                        mode: configuration.useXPC ? .xpc : .standalone,
                        receiveInterface: configuration.defaultReceiveInterface
                    )
                    let afpTransport = factory.createTransport(
                        transport: tx,
                        serverAddress: addr,
                        localNode: txSpec.localNode
                    )
                    try await afpTransport.connect()
                    do {
                        let statusData = try await afpTransport.getServerStatus()
                        let info = try AFPServerInfo(data: statusData)
                        await afpTransport.disconnect()
                        out["afp"] = .object([
                            "server_name": .string(info.serverName),
                            "machine_type": .string(info.machineType),
                            "afp_versions": .array(info.afpVersions.map { .string($0) }),
                            "uams": .array(info.uamList.map { .string($0) }),
                            "flags": .int(Int(info.serverFlags.rawValue)),
                            "supports_change_password": .bool(info.serverFlags.contains(.supportsChangeablePasswords)),
                        ])
                        out["reachable"] = .bool(true)
                    } catch {
                        await afpTransport.disconnect()
                        throw error
                    }
                } catch {
                    out["afp_error"] = .string(error.localizedDescription)
                }
            }
        } catch {
            await opened.io.close()
            throw error
        }

        return .object(out)
    }

    // MARK: - Network Time Client (`time_query`: TimeLord ATP + SNTP UDP 123)

    public func queryTime(
        protocolMode: String,
        target: String?,
        transport: TransportSpec?,
        zone: String?,
        port: UInt16?,
        ntpVersion: UInt8?,
        localTime: Bool,
        timeoutSeconds: Double
    ) async throws -> Value {
        let lowerMode = protocolMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let timeoutDur = Duration.milliseconds(max(250, Int((timeoutSeconds * 1000.0).rounded())))

        if lowerMode == "sntp" || lowerMode == "ntp" {
            let host = (target ?? transport?.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("'target' host/IP is required for SNTP time_query.")
            }
            let effectivePort = port ?? transport?.port ?? SNTPConstants.defaultPort
            let effectiveVersion = ntpVersion ?? 4
            let res = try await SNTPClient.query(
                host: host,
                port: effectivePort,
                version: effectiveVersion,
                timeout: timeoutDur
            )
            let iso = ISO8601DateFormatter()
            return .object([
                "protocol": .string("sntp"),
                "host": .string(host),
                "port": .int(Int(effectivePort)),
                "ntp_version": .int(Int(res.reply.version)),
                "stratum": .int(Int(res.reply.stratum)),
                "server_time_iso": .string(iso.string(from: res.serverDate)),
                "round_trip_ms": .double((res.roundTripSeconds * 1000.0 * 100.0).rounded() / 100.0),
            ])
        }

        // AppleTalk ATP TimeLord query
        let tx = try resolveAppleTalkTransport(transport)
        let replySocket: UInt8 = 0x26
        let opened = try await openDatagramIO(transport: tx, replySocket: replySocket)
        do {
            let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: opened.interface,
                io: opened.io,
                replySocket: replySocket,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )
            let serverSpec = target ?? "="
            let targetAddr: AppleTalkAddress
            var serverName = serverSpec
            if let direct = try? AddressParser.parseAddress(serverSpec) {
                targetAddr = direct
            } else {
                let parsed = NBPNameParser.parse(serverSpec, defaultType: TimeLordConstants.nbpType)
                let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                    io: opened.io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    router: discovery.router,
                    object: parsed.object,
                    type: TimeLordConstants.nbpType,
                    zone: zone ?? parsed.zone,
                    timeout: timeoutDur,
                    retryInterval: .seconds(1)
                )
                guard let first = tuples.first else {
                    await opened.io.close()
                    throw AfterTalkMCPError.operationFailed("No TimeLord server matching '\(serverSpec)' found.")
                }
                targetAddr = AppleTalkAddress(network: first.network, node: first.node, socket: first.socket)
                serverName = "\(first.object):\(first.type)@\(first.zone)"
            }

            let res = try await TimeLordClient.query(
                io: opened.io,
                localSocket: replySocket,
                serverAddress: targetAddr,
                timeout: timeoutDur
            )
            await opened.io.close()

            let tzMode: TimeLordTimeZoneMode = localTime ? .local : .gmt
            let iso = ISO8601DateFormatter()
            return .object([
                "protocol": .string("timelord"),
                "server": .string(serverName),
                "address": .string("\(res.serverAddress.network).\(res.serverAddress.node).\(res.serverAddress.socket)"),
                "mac_timestamp": .int(Int(res.macTimestamp)),
                "time_zone_mode": .string(localTime ? "local" : "gmt"),
                "server_time_iso": .string(iso.string(from: res.date(mode: tzMode))),
                "round_trip_ms": .double((res.roundTripSeconds * 1000.0 * 100.0).rounded() / 100.0),
            ])
        } catch {
            await opened.io.close()
            throw error
        }
    }

    public func networkTopologySnapshot() async -> Value {
        let routerSnapshots: [Value] = await {
            var list: [Value] = []
            for entry in services.values {
                if case .router(let r) = entry.handle {
                    list.append(encodeRouterSnapshot(await r.snapshot(), serviceID: entry.id))
                }
            }
            return list
        }()
        let macipSnapshots: [Value] = await {
            var list: [Value] = []
            for entry in services.values {
                if case .macip(let g, _) = entry.handle {
                    list.append(encodeMacIPSnapshot(await g.snapshot(), serviceID: entry.id))
                }
            }
            return list
        }()
        return .object([
            "last_discovery": lastDiscoverySummary,
            "routers": .array(routerSnapshots),
            "macip_gateways": .array(macipSnapshots),
            "active_sessions": await sessionsSnapshot(),
        ])
    }
}
#endif
import AppleTalkP2P
import AppleTalkRouter
import MacIPGateway
