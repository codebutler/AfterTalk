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
import Utilities
import AfterTalkClient
import PAPProtocol
public import AfterTalkDaemon
import TimeServer
import Shared

extension StandaloneMCPBackend {

    // MARK: - AppleTalk Zones & Discovery

    public func listZones(transport: TransportSpec?, localOnly: Bool, timeoutSeconds: Double) async throws -> Value {
        let probeMs = max(250, MCPArgument.milliseconds(seconds: timeoutSeconds * 0.35))
        let queryMs = max(600, MCPArgument.milliseconds(seconds: timeoutSeconds * 0.65))
        let (interface, localAddr, discovery) = try await withClient(
            transport: transport,
            replySocket: 0x20,
            setup: AppleTalkClientSetup(
                zones: localOnly ? .local : .all,
                probeTimeout: .milliseconds(probeMs),
                queryTimeout: .milliseconds(queryMs)
            )
        ) { ($0.interface, $0.address, $0.discovery) }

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
            "interface": .string(interface),
            "local_address": .string("\(localAddr.network).\(localAddr.node)"),
            "router": routerVal,
            "my_zone": discovery.myZone.map { .string($0) } ?? .null,
            "zones": .array(discovery.zones.map { .string($0) }),
        ])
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
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 250)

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
            p2pPeers = await peerValues()
        }

        // 4. AppleTalk NBP / InterPoll
        if lowerType != "bonjour" && lowerType != "slp" && lowerType != "tcp" && lowerType != "p2p" {
            let opened: OpenedAppleTalkIO?
            do {
                opened = try await openDatagramIO(transport: resolveAppleTalkTransport(transport), replySocket: 0x20)
            } catch {
                // The other searches are still useful, unless the caller asked for this network.
                guard transport == nil else { throw error }
                opened = nil
            }
            if let opened {
                do {
                    (zones, nbpEntities, gameLobbies) = try await lookUpEntities(
                        on: opened,
                        object: nbpObject ?? "=",
                        type: gamesOnly ? "=" : (nbpType ?? "AFPServer"),
                        zone: zone,
                        gamesOnly: gamesOnly,
                        timeout: timeoutDur
                    )
                } catch {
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
            result["machines"] = .array(Self.machineCards(entities: nbpEntities, saved: saved))
        }

        let summary = Value.object(result)
        lastDiscoverySummary = summary
        await eventBus.notifyResourceUpdated("aftertalk://network/topology")
        return summary
    }

    /// Trusted peers, then those in the public directory that are not trusted.
    private func peerValues() async -> [Value] {
        guard let mgr = try? await ensureP2PManager() else { return [] }
        var p2pPeers: [Value] = []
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
        return p2pPeers
    }

    /// Asks the network for names, and returns its zones, the names found and the games among them.
    private func lookUpEntities(
        on opened: OpenedAppleTalkIO,
        object: String,
        type: String,
        zone: String?,
        gamesOnly: Bool,
        timeout: Duration
    ) async throws -> (zones: [String], entities: [Value], gameLobbies: [Value]) {
        let (_, inspection) = try await withCleanup({ await opened.io.close() }) {
            try await AppleTalkZoneDiscovery.inspectNetwork(
                interface: opened.interface,
                io: opened.io,
                replySocket: 0x20,
                object: object,
                type: type,
                targetZone: zone == "*" ? nil : zone,
                queryAllZones: (zone == "*") || (gamesOnly && zone == nil),
                probeTimeout: .milliseconds(350),
                queryTimeout: timeout,
                lookupTimeout: timeout
            )
        }
        var entityValues: [Value] = []
        var gameLobbies: [Value] = []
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
        return (inspection.zones, entityValues, gameLobbies)
    }

    /// One card for each Mac: what it offers on AppleTalk, and whether a password is saved for it.
    private static func machineCards(entities nbpEntities: [Value], saved: [SavedServer]) -> [Value] {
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
        return machines.values.sorted {
            ($0["name"]?.stringValue ?? "") < ($1["name"]?.stringValue ?? "")
        }.map { .object($0) }
    }

    public func probeTarget(
        target: String,
        transport: TransportSpec?,
        checks: [String]?,
        pingCount: Int,
        payloadSize: Int,
        deep: Bool = false,
        username: String? = nil,
        password: String? = nil
    ) async throws -> Value {
        let rawChecks = Set((checks ?? ["resolve", "ping", "afp", "ana", "timbuktu", "ppc", "pap", "session"]).map { $0.lowercased() })
        let allRequested = rawChecks.contains("all")
        let wanted: Set<String> = allRequested
            ? ["resolve", "ping", "afp", "ana", "timbuktu", "ppc", "pap", "finder", "time", "session"]
            : rawChecks
        var out: [String: Value] = ["target": .string(target)]

        // Check active sessions first
        let openSession = sessions[target]
        // The other checks go to the server of the session.
        let transport = openSession?.transport ?? transport
        if wanted.contains("session"), let managed = openSession {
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
        // `nil` is AppleTalk on the network that the other settings name, or the default one.
        let mode = transport?.type?.lowercased()
            ?? savedMatch?.transportType.lowercased()
            ?? Self.modeOfUntypedTransport(transport, target: effectiveHost)

        let runDeep = deep || wanted.contains("finder")
        let options = RemoteHostProbeOptions(
            probeNBP: mode != "tcp" && (runDeep || wanted.contains("resolve") || wanted.contains("afp") || wanted.contains("ana") || wanted.contains("timbuktu") || wanted.contains("ppc") || wanted.contains("pap")),
            probeAARP: mode != "tcp" && wanted.contains("resolve"),
            probePing: mode != "tcp" && wanted.contains("ping"),
            probeAFP: wanted.contains("afp"),
            probeANA: wanted.contains("ana"),
            probeTimbuktu: wanted.contains("timbuktu"),
            probePPC: wanted.contains("ppc"),
            probePAP: mode != "tcp" && wanted.contains("pap"),
            pingCount: pingCount,
            pingPayloadSize: payloadSize
        )

        let probeTarget: RemoteHostProbeTarget
        var ioFactory: RemoteHostDatagramIOFactory? = nil
        if mode == "tcp" {
            probeTarget = RemoteHostProbeTarget(
                id: "mcp:tcp:\(effectiveHost)",
                title: savedMatch?.name ?? effectiveHost,
                fabricLabel: "TCP/IP",
                tcpHost: effectiveHost,
                tcpPort: effectivePort,
                anaUDPPort: wanted.contains("ana") ? 3283 : nil,
                timbuktuUDPPort: wanted.contains("timbuktu") ? 407 : nil,
                eppcPort: (wanted.contains("ppc") || runDeep) ? 3031 : nil
            )
        } else {
            (probeTarget, ioFactory) = try appleTalkProbeTarget(
                host: effectiveHost,
                saved: savedMatch,
                transport: transport,
                mode: mode
            )
        }

        var hostInfo = await RemoteHostInspectorService.probePassive(
            target: probeTarget,
            options: options,
            ioFactory: ioFactory
        )

        if runDeep {
            // A saved password belongs to the saved address. With a transport from the caller it could go
            // to another machine, which is why `afp_connect` refuses that combination.
            // Another Mac can have the address of an AppleTalk server by now, so that one must still have its name.
            let isSavedServer = mode == "tcp" || hostInfo.nbpEntities.contains {
                $0.object.caseInsensitiveCompare(savedMatch?.name ?? "") == .orderedSame
            }
            let savedLogin = MCPStoredSecrets.areAllowed && transport == nil && isSavedServer ? savedMatch : nil
            let creds = RemoteHostDeepProbeCredentials(
                username: username ?? savedLogin?.username ?? "",
                password: password ?? savedLogin?.password ?? "",
                tryGuestPPC: true
            )
            hostInfo = await RemoteHostInspectorService.probeDeep(
                target: probeTarget,
                existing: hostInfo,
                credentials: creds,
                ioFactory: ioFactory
            )
        }

        if let detectedIcon = VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
            isDedicatedPrinter: false,
            machineType: hostInfo.bestMachineType,
            displayName: hostInfo.title,
            nbpTypes: hostInfo.nbpEntities.map(\.type)
        ) {
            out["hardware_icon"] = .string(detectedIcon.rawValue)
        }
        if mode == "tcp", wanted.contains("time") {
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

        let reachable = (hostInfo.ping?.isReachable == true)
            || hostInfo.afp != nil
            || hostInfo.ana != nil
            || hostInfo.timbuktu != nil
            || !hostInfo.ppcPorts.isEmpty
            || hostInfo.pap != nil
            || hostInfo.finder != nil
            || !hostInfo.nbpEntities.isEmpty
        out["reachable"] = .bool(reachable)
        out["host_info"] = MCPValueCodec.encodeValue(hostInfo)
        out["summary"] = .string(hostInfo.formattedPlainTextSummary())

        return .object(out)
    }

    /// What to probe on an AppleTalk network, and how to open sockets there.
    private func appleTalkProbeTarget(
        host effectiveHost: String,
        saved savedMatch: SavedServer?,
        transport: TransportSpec?,
        mode: String?
    ) throws -> (target: RemoteHostProbeTarget, ioFactory: RemoteHostDatagramIOFactory) {
        var txSpec = transport ?? savedMatch.map(Self.transportSpec(of:)) ?? TransportSpec()
        txSpec.type = mode
        // The target is found by name or address below, so a name here must not stand for a TCP host.
        txSpec.host = nil
        // For AURP, `interface` of a saved server is the remote router.
        if transport != nil, txSpec.interface == nil, mode != "aurp", let saved = savedMatch, saved.transportType == mode {
            txSpec.interface = saved.interface
        }
        let tx = try resolveAppleTalkTransport(txSpec)
        let runtimeMode: RuntimeMode = configuration.useXPC ? .xpc : .standalone
        let iface = tx.appleTalkInterface ?? NetworkInterfaces.defaultEthernetInterface()

        var net: UInt16?
        var nd: UInt8?
        var afpSock: UInt8?
        var title = savedMatch?.name ?? effectiveHost
        var zone = "*"
        if let full = try? AddressParser.parseAddress(effectiveHost) {
            net = full.network
            nd = full.node
            if full.socket != 0 { afpSock = full.socket }
            title = "\(full.network).\(full.node)"
        } else if let pair = try? AddressParser.parseAddressWithoutSocket(effectiveHost) {
            net = pair.network
            nd = pair.node
            title = "\(pair.network).\(pair.node)"
        } else {
            let parsed = NBPNameParser.parse(effectiveHost)
            title = parsed.object
            zone = parsed.zone
        }

        let probeTarget = RemoteHostProbeTarget(
            id: "mcp:at:\(title)",
            title: title,
            zone: zone,
            fabricLabel: NetworkMapSnapshot.fabric(forInterface: iface).displayName,
            interfaceName: iface,
            appleTalkNetwork: net,
            appleTalkNode: nd,
            afpSocket: afpSock
        )
        return (probeTarget, { socket in
            try AppleTalkDatagramOpener.make(
                transport: tx,
                mode: runtimeMode,
                replySocket: socket
            ).io
        })
    }

    /// The network of a `transport` without a type: `"tcp"`, or `nil` for AppleTalk. A setting that only an
    /// AppleTalk network has decides before the form of `target`.
    private static func modeOfUntypedTransport(_ transport: TransportSpec?, target: String) -> String? {
        let hasAppleTalkSetting = [
            transport?.interface, transport?.ltoudpGroup, transport?.aurpPeer, transport?.serialDevice,
        ]
            .contains { AppleTalkDatagramOpener.given($0) != nil }
        return hasAppleTalkSetting || NetworkInterfaces.isAppleTalkTarget(target) ? nil : "tcp"
    }

    /// The protocol for `time_query` when the caller names none: SNTP for a host name with a dot or an IP
    /// address, TimeLord for anything else and for an AppleTalk transport.
    static func defaultTimeProtocol(target: String?, transport: TransportSpec?) -> String {
        let target = target?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let transport {
            // SNTP takes the host from the target, so a TCP transport may come without one.
            if transport.type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "tcp" { return "sntp" }
            let network = try? transport.resolveNetworkTransport().transport
            if case .tcp? = network { return "sntp" }
            return "timelord"
        }
        guard NetworkInterfaces.detectTransport(from: target) == "tcp" else { return "timelord" }
        // Only a name with a dot can be told from that of a TimeLord server, which may have spaces, and
        // is followed by a type and zone (`object:type@zone` or `object:type:zone`) in full.
        let colons = target.count { $0 == ":" }
        let isHost = target.contains(".") && colons == 0 && !target.contains { $0 == " " || $0 == "@" }
        let isIPv6 = colons > 1 && target.prefix { $0 != "%" }.allSatisfy { $0.isHexDigit || ":.[]".contains($0) }
        return isHost || isIPv6 || target.lowercased() == "localhost" ? "sntp" : "timelord"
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
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 250)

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
        let (serverName, res) = try await withClient(transport: transport, replySocket: 0x26) { client in
            let serverSpec = target ?? "="
            let targetAddr: AppleTalkAddress
            var serverName = serverSpec
            if let direct = try? AddressParser.parseAddress(serverSpec) {
                targetAddr = direct
            } else {
                let parsed = NBPNameParser.parse(serverSpec, defaultType: TimeLordConstants.nbpType)
                let tuples = try await client.lookUp(
                    object: parsed.object,
                    type: TimeLordConstants.nbpType,
                    zone: zone ?? parsed.zone,
                    timeout: timeoutDur
                )
                guard let first = tuples.first else {
                    throw AfterTalkMCPError.operationFailed("No TimeLord server matching '\(serverSpec)' found.")
                }
                targetAddr = AppleTalkAddress(network: first.network, node: first.node, socket: first.socket)
                serverName = "\(first.object):\(first.type)@\(first.zone)"
            }

            let res = try await TimeLordClient.query(
                io: client.io,
                localSocket: client.socket,
                serverAddress: targetAddr,
                timeout: timeoutDur
            )
            return (serverName, res)
        }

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
    }

    public func networkTopologySnapshot() async -> Value {
        let routerSnapshots: [Value] = await daemonSupervisor.routerSnapshots().map { $0.toMCPValue() }
        let macipSnapshots: [Value] = await daemonSupervisor.macipSnapshots().map { $0.toMCPValue() }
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
