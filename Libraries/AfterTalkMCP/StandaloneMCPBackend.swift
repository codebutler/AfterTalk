// StandaloneMCPBackend.swift
// AfterTalkMCP
//
// Full headless AfterTalkMCPBackend actor covering all 18 live AfterTalk libraries:
// discovery, InterPoll, AEP ping, Packet Monitor ring buffer, AFP sessions & FileTarget
// (including ClassicMacArchives + PICT/snd/styl/icons), PAP/LPR printing, all 10 managed
// services, P2P Trusted Peers, OS mounts (AFPFuse/FSKit), and PPCToolbox Program Linking.

#if !os(WASI)
import Foundation
import Logging
import MCP
import AppleTalkCore
import AFPProtocol
import AFPServer
import AFPSession
import AFPFuse
import AfterTalkClient
import AppleTalkRouter
import AppleTalkP2P
import AppleNetworkAssistant
import ClassicMacArchives
import MacIPGateway
import PAPProtocol
import PPCToolbox
import TimeServer
import ARAPServer
import NetBootServer
import RetroProxy
import Shared
import Utilities

/// Full-featured headless ``AfterTalkMCPBackend`` actor.
///
/// Also reused as the fallback/helper layer by `GUIMCPBackend` for operations
/// not directly held in `AppState` (eliminating code duplication between CLI and GUI!).
public actor StandaloneMCPBackend: AfterTalkMCPBackend {
    public nonisolated let configuration: MCPConfiguration
    public nonisolated let eventBus: MCPEventBus
    public nonisolated let coordinator: MachineCoordinator
    let transferTracker: MCPTransferTracker

    let logger = Logger(label: "com.codebutler.aftertalk.mcp.backend")

    // MARK: - AFP Session Pool

    struct ManagedAFPSession {
        let id: String
        let session: AFPSession
        let serverName: String
        let hostDescription: String
        let transportType: String
        let serverKey: String?
        let isReadOnly: Bool
        var lastUsed: Date
        var openVolumes: Set<String>
        var loginMessage: String?
        var noticeTask: Task<Void, Never>?
    }

    var sessions: [String: ManagedAFPSession] = [:]
    var nextSessionNumber: Int = 1

    // MARK: - ANA / ARD Persistent Session Pool

    struct ManagedANASession {
        let id: String
        let session: ANASession
        let target: String
        let transportType: String
        var lastUsed: Date
    }

    var anaSessions: [String: ManagedANASession] = [:]
    var nextANASessionNumber: Int = 1

    // MARK: - Packet Monitor Ring Buffer (2,000 packets)

    struct PacketBufferState {
        static let capacity = 2000
        var isCapturing: Bool = false
        var interface: String = ""
        var modeLabel: String = ""
        var packets: [DecodedAppleTalkPacket] = []
        var totalCaptured: UInt64 = 0
        var nextID: UInt64 = 1
        var selectedPacketID: UInt64? = nil
        var task: Task<Void, Never>? = nil
    }

    var packetBuffer = PacketBufferState()

    // MARK: - Managed Services Registry

    enum RunningServiceHandle {
        case packetMonitor
        case afpServer(server: AFPServerCore, task: Task<Void, Never>, configSummary: Value)
        case printServer(
            papServers: [PAPServer],
            lprServer: LPRServer?,
            io: (any AppleTalkDatagramIO)?,
            jobs: PrintJobRecorder,
            configSummary: Value
        )
        case router(router: AppleTalkRouter)
        case macip(gateway: MacIPGateway, io: any AppleTalkDatagramIO)
        case timeServer(timeLord: TimeLordServer?, sntp: SNTPServer?, io: (any AppleTalkDatagramIO)?)
        case netboot(coordinator: NetBootServerCoordinator)
        case retroProxy(http: RetroHTTPProxyServer?, tls: RetroTLSBridgeServer?)
        case arap(server: ARAPServer)
        case adspBridge(task: Task<Void, Never>, summary: Value)
    }

    struct ManagedServiceEntry {
        let id: String
        let kind: String
        let startedAt: Date
        let handle: RunningServiceHandle
    }

    var services: [String: ManagedServiceEntry] = [:]
    var nextServiceNumber: Int = 1

    // MARK: - P2P Manager (lazy-initialized)

    var p2pManager: P2PManager?
    var p2pStarted: Bool = false

    // MARK: - Linux FUSE Mount Sessions

    #if os(Linux)
    var fuseMounts: [String: (session: FuseMountSession, client: AFPClient, volumeID: UInt16, volumeName: String, host: String, task: Task<Void, Never>)] = [:]
    #endif

    // MARK: - Cached Last Discovery

    var lastDiscoverySummary: Value = .object([:])

    public init(
        configuration: MCPConfiguration = MCPConfiguration(),
        eventBus: MCPEventBus = MCPEventBus(),
        coordinator: MachineCoordinator? = nil
    ) {
        self.configuration = configuration
        self.eventBus = eventBus
        self.coordinator = coordinator ?? MachineCoordinator(pacingMilliseconds: configuration.perMachinePacingMilliseconds)
        self.transferTracker = MCPTransferTracker(eventBus: eventBus)
    }

    public func transfersSnapshot() async -> Value {
        await transferTracker.snapshot()
    }

    // MARK: - Capabilities & Host Introspection

    public func capabilitiesSnapshot() async -> Value {
        #if os(macOS)
        let platform = "macOS"
        #elseif os(Linux)
        let platform = "Linux"
        #else
        let platform = "Other"
        #endif
        return .object([
            "server_name": .string(configuration.serverName),
            "server_version": .string(configuration.serverVersion),
            "mode": .string(configuration.mode.rawValue),
            "platform": .string(platform),
            "read_only": .bool(configuration.readOnly),
            "enabled_profiles": .array(configuration.enabledProfiles.map(\.rawValue).sorted().map { .string($0) }),
            "available_profiles": .array(MCPProfile.allCases.map(\.rawValue).map { .string($0) }),
            "supported_transports": .array(["tcp", "ethertalk", "ltoudp", "aurp", "tashtalk", "p2p", "bonjour", "slp"].map { .string($0) }),
            "supported_file_targets": .array(["afp", "local", "disk_image", "archive"].map { .string($0) }),
            "supported_service_kinds": .array([
                "packet_monitor", "afp_server", "print_server", "router", "macip",
                "time_server", "netboot", "retro_proxy", "arap", "adsp_bridge"
            ].map { .string($0) }),
            "default_interface": configuration.defaultInterface.map { .string($0) } ?? .string(NetworkInterfaces.defaultEthernetInterface()),
            "use_xpc": .bool(configuration.useXPC),
            "socket_path": .string(configuration.socketPath),
        ])
    }

    public func listInterfaces() async -> Value {
        let defaultIface = NetworkInterfaces.defaultEthernetInterface()
        let active = NetworkInterfaces.allEthernetInterfaces()
        let ethList: [Value] = active.map { iface in
            let mac = NetworkInterfaces.macAddress(for: iface)?.map { String(format: "%02x", $0) }.joined(separator: ":")
            return .object([
                "name": .string(iface),
                "is_default": .bool(iface == defaultIface),
                "mac_address": mac.map { .string($0) } ?? .null,
            ])
        }
        let serials: [Value] = SerialPortDiscovery.availableDevices().map { dev in
            .object([
                "path": .string(dev.path),
                "name": .string(dev.name),
                "kind": .string(dev.kind.rawValue),
            ])
        }
        return .object([
            "default_interface": .string(defaultIface),
            "runtime_mode": .string(configuration.useXPC ? "xpc" : "standalone"),
            "ethernet_interfaces": .array(ethList),
            "serial_devices": .array(serials),
        ])
    }

    public func savedServersSnapshot() async -> Value {
        let records = loadSavedServersSafe()
        let items: [Value] = records.map { s in
            .object([
                "key": .string(s.key),
                "name": .string(s.name),
                "transport_type": .string(s.transportType),
                "host": .string(s.host),
                "port": .int(Int(s.port)),
                "interface": s.interface.map { .string($0) } ?? .null,
                "is_guest": .bool(s.isGuest),
                "username": .string(s.username),
                "has_saved_password": .bool(!s.password.isEmpty),
                "last_volume": .string(s.lastVolume),
                "last_connected": .string(ISO8601DateFormatter().string(from: s.lastConnected)),
            ])
        }
        return .object([
            "count": .int(items.count),
            "servers": .array(items),
        ])
    }

    func loadSavedServersSafe() -> [SavedServer] {
        #if os(macOS)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let url = appSupport.appendingPathComponent("AfterTalkGUI/servers.json")
        #else
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/aftertalk/servers.json")
        #endif
        guard let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var loaded = (try? dec.decode([SavedServer].self, from: data)) ?? []
        #if os(macOS)
        for i in loaded.indices {
            if loaded[i].password.isEmpty {
                loaded[i].password = KeychainCredentialStore.get(serverKey: loaded[i].key, kind: .loginPassword)
            }
            if loaded[i].volumePassword.isEmpty {
                loaded[i].volumePassword = KeychainCredentialStore.get(serverKey: loaded[i].key, kind: .volumePassword)
            }
        }
        #endif
        return loaded
    }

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
        timeoutSeconds: Double
    ) async throws -> Value {
        let lowerType = transport?.type?.lowercased()
        let timeoutDur = Duration.milliseconds(max(250, Int((timeoutSeconds * 1000.0).rounded())))

        var nbpEntities: [Value] = []
        var zones: [String] = []
        var bonjourList: [Value] = []
        var slpList: [Value] = []

        // 1. Bonjour (_afpovertcp._tcp)
        if lowerType == nil || lowerType == "bonjour" || lowerType == "tcp" {
            let found = await AFPServerProber.discoverBonjour(timeout: min(timeoutDur, .seconds(2)), probeServers: probeAFP)
            bonjourList = found.map { MCPValueCodec.encodeValue($0) }
        }

        // 2. SLP (UDP 427)
        if lowerType == nil || lowerType == "slp" || lowerType == "tcp" {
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

        // 3. AppleTalk NBP / InterPoll
        if lowerType != "bonjour" && lowerType != "slp" && lowerType != "tcp" {
            if let tx = try? resolveAppleTalkTransport(transport),
               let opened = try? await openDatagramIO(transport: tx, replySocket: 0x20) {
                do {
                    let effectiveType = nbpType ?? "AFPServer"
                    let effectiveObject = nbpObject ?? "="
                    let (_, inspection) = try await AppleTalkZoneDiscovery.inspectNetwork(
                        interface: opened.interface,
                        io: opened.io,
                        replySocket: 0x20,
                        object: effectiveObject,
                        type: effectiveType,
                        targetZone: zone == "*" ? nil : zone,
                        queryAllZones: zone == "*",
                        probeTimeout: .milliseconds(350),
                        queryTimeout: timeoutDur,
                        lookupTimeout: timeoutDur
                    )
                    await opened.io.close()
                    zones = inspection.zones
                    var entityValues: [Value] = []
                    for entity in inspection.entities {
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
            "bonjour_servers": .array(bonjourList),
            "slp_servers": .array(slpList),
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

        // Check if target matches a SavedServer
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
            return .object(out)
        }

        // AppleTalk target: resolve NBP/AARP + optional AEP ping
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
            } else if wanted.contains("resolve") || wanted.contains("ping") {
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
                    let pingRes = try await pingClient.ping(
                        target: pingTarget,
                        configuration: pingCfg
                    )
                    let stats = pingRes.statistics
                    func msValue(_ dur: Duration?) -> Value {
                        guard let dur else { return .null }
                        let c = dur.components
                        return .double(Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1e15)
                    }
                    out["ping"] = .object([
                        "transmitted": .int(stats.transmitted),
                        "received": .int(stats.received),
                        "loss_percent": .double(stats.packetLossPercent),
                        "min_ms": msValue(stats.minRTT),
                        "avg_ms": msValue(stats.avgRTT),
                        "max_ms": msValue(stats.maxRTT),
                    ])
                    out["reachable"] = .bool(stats.received > 0)
                }
            } else {
                out["reachable"] = .bool(false)
            }
            await opened.io.close()
        } catch {
            await opened.io.close()
            throw error
        }

        return .object(out)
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

    // MARK: - Packet Inspector (One-Shot Sniff, Live Ring Buffer, Raw Dissector)

    public func sniffPackets(
        transport: TransportSpec?,
        protocols: [String]?,
        maxPackets: Int,
        durationSeconds: Double,
        includeHex: Bool,
        redactCredentials: Bool
    ) async throws -> Value {
        let allowed = parseProtocolFilter(protocols)
        let tx = try resolveAppleTalkTransport(transport)
        let opened = try await openDatagramIO(transport: tx, replySocket: 0x20)
        var captured: [DecodedAppleTalkPacket] = []
        let deadline = ContinuousClock.now + .milliseconds(Int((durationSeconds * 1000.0).rounded()))
        var nextID: UInt64 = 1

        do {
            while captured.count < maxPackets && ContinuousClock.now < deadline && !Task.isCancelled {
                if let localEther = opened.localEtherTalk {
                    if let frame = try await localEther.readFrame() {
                        await localEther.clearPendingDatagrams()
                        if let pkt = AppleTalkPacketDecoder.decodeFrame(
                            frame,
                            timestamp: Date(),
                            interface: opened.interface,
                            id: nextID
                        ) {
                            nextID += 1
                            if allowed.isEmpty || allowed.contains(pkt.protocolKind) {
                                captured.append(pkt)
                            }
                        }
                    } else {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                } else {
                    if let dg = try await opened.io.readDDP() {
                        let pkt = AppleTalkPacketDecoder.decodeDatagram(
                            dg,
                            timestamp: Date(),
                            interface: opened.interface,
                            id: nextID
                        )
                        nextID += 1
                        if allowed.isEmpty || allowed.contains(pkt.protocolKind) {
                            captured.append(pkt)
                        }
                    } else {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
            }
            await opened.io.close()
        } catch {
            await opened.io.close()
            throw error
        }

        return .object([
            "interface": .string(opened.interface),
            "captured_count": .int(captured.count),
            "packets": .array(captured.map {
                Self.encodePacket($0, includeDetails: true, includeHex: includeHex, redactCredentials: redactCredentials)
            }),
        ])
    }

    public func queryPackets(
        packetID: String?,
        protocols: [String]?,
        search: String?,
        source: String?,
        destination: String?,
        sinceID: UInt64?,
        limit: Int,
        includeDetails: Bool,
        includeHex: Bool,
        redactCredentials: Bool
    ) async throws -> Value {
        if let pidStr = packetID {
            let targetID: UInt64?
            if pidStr.lowercased() == "selected" {
                targetID = packetBuffer.selectedPacketID
            } else {
                targetID = UInt64(pidStr)
            }
            guard let id = targetID, let match = packetBuffer.packets.first(where: { $0.id == id }) else {
                throw AfterTalkMCPError.invalidArgument("Packet '\(pidStr)' not found in ring buffer.")
            }
            return Self.encodePacket(match, includeDetails: true, includeHex: includeHex, redactCredentials: redactCredentials)
        }

        let allowed = parseProtocolFilter(protocols)
        let query = search?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filtered = packetBuffer.packets.filter { pkt in
            if let since = sinceID, pkt.id <= since { return false }
            if !allowed.isEmpty && !allowed.contains(pkt.protocolKind) { return false }
            if !query.isEmpty && !pkt.matches(protocols: [], searchQuery: query) { return false }
            if let src = source, !src.isEmpty, !pkt.sourceAddress.localizedCaseInsensitiveContains(src) { return false }
            if let dst = destination, !dst.isEmpty, !pkt.destinationAddress.localizedCaseInsensitiveContains(dst) { return false }
            return true
        }
        let slice = Array(filtered.suffix(limit))
        return .object([
            "is_capturing": .bool(packetBuffer.isCapturing),
            "interface": .string(packetBuffer.interface),
            "total_captured": .int(Int(packetBuffer.totalCaptured)),
            "buffered_count": .int(packetBuffer.packets.count),
            "matched_count": .int(filtered.count),
            "selected_packet_id": packetBuffer.selectedPacketID.map { .int(Int($0)) } ?? .null,
            "packets": .array(slice.map {
                Self.encodePacket($0, includeDetails: includeDetails, includeHex: includeHex, redactCredentials: redactCredentials)
            }),
        ])
    }

    public nonisolated func decodeRawPacket(data: String, layer: String, redactCredentials: Bool) throws -> Value {
        let rawBytes = try Self.parseHexOrBase64(data)
        let packet: DecodedAppleTalkPacket
        switch layer.lowercased() {
        case "ddp_datagram", "ddp":
            guard rawBytes.count >= 13 else {
                throw AfterTalkMCPError.invalidArgument("DDP datagram must be at least 13 bytes (Long DDP header).")
            }
            let destNet = UInt16(rawBytes[4]) << 8 | UInt16(rawBytes[5])
            let srcNet = UInt16(rawBytes[6]) << 8 | UInt16(rawBytes[7])
            let destNode = rawBytes[8]
            let srcNode = rawBytes[9]
            let destSocket = rawBytes[10]
            let srcSocket = rawBytes[11]
            let proto = rawBytes[12]
            let payload = rawBytes.count > 13 ? rawBytes.subdata(in: 13..<rawBytes.count) : Data()
            let dg = AppleTalkDatagram(
                sourceNet: srcNet,
                sourceNode: srcNode,
                sourceSocket: srcSocket,
                destinationNet: destNet,
                destinationNode: destNode,
                destinationSocket: destSocket,
                protocolType: proto,
                payload: payload
            )
            packet = AppleTalkPacketDecoder.decodeDatagram(dg, timestamp: Date(), interface: "raw", id: 1)

        default:
            guard let decoded = AppleTalkPacketDecoder.decodeFrame(rawBytes, timestamp: Date(), interface: "raw", id: 1) else {
                throw AfterTalkMCPError.invalidArgument("Bytes could not be decoded as an AppleTalk Ethernet/802.3 SNAP frame.")
            }
            packet = decoded
        }
        return Self.encodePacket(packet, includeDetails: true, includeHex: true, redactCredentials: redactCredentials)
    }

    public func packetsResourceSnapshot() async -> Value {
        let recent = packetBuffer.packets.suffix(50).map {
            Self.encodePacket($0, includeDetails: false, includeHex: false, redactCredentials: true)
        }
        return .object([
            "is_capturing": .bool(packetBuffer.isCapturing),
            "interface": .string(packetBuffer.interface),
            "mode": .string(packetBuffer.modeLabel),
            "total_captured": .int(Int(packetBuffer.totalCaptured)),
            "buffered_count": .int(packetBuffer.packets.count),
            "selected_packet_id": packetBuffer.selectedPacketID.map { .int(Int($0)) } ?? .null,
            "recent_packets": .array(recent),
        ])
    }

    // MARK: - Internal Transport & Packet Formatting Helpers

    func resolveAppleTalkTransport(_ spec: TransportSpec?) throws -> Shared.NetworkTransport {
        let effective = spec ?? TransportSpec(
            type: configuration.defaultTransportType ?? "ethertalk",
            interface: configuration.defaultInterface ?? NetworkInterfaces.defaultEthernetInterface()
        )
        let (tx, _) = try effective.resolveNetworkTransport(
            defaultInterface: configuration.defaultInterface,
            defaultTransportType: configuration.defaultTransportType
        )
        return tx
    }

    func openDatagramIO(
        transport: Shared.NetworkTransport,
        replySocket: UInt8 = 0x20,
        isServerNode: Bool = false,
        preferredNode: UInt8? = nil
    ) async throws -> OpenedAppleTalkIO {
        try await AppleTalkDatagramOpener.open(
            transport: transport,
            mode: configuration.useXPC ? .xpc : .standalone,
            replySocket: replySocket,
            receiveInterface: configuration.defaultReceiveInterface,
            isServerNode: isServerNode,
            preferredNode: preferredNode,
            promiscuous: true
        )
    }

    func parseProtocolFilter(_ list: [String]?) -> Set<AppleTalkPacketProtocol> {
        guard let list, !list.isEmpty else { return [] }
        return AppleTalkPacketProtocol.parseFilterList(list.joined(separator: ",")).protocols
    }

    public nonisolated static func encodePacket(
        _ pkt: DecodedAppleTalkPacket,
        includeDetails: Bool,
        includeHex: Bool,
        redactCredentials: Bool
    ) -> Value {
        var obj: [String: Value] = [
            "id": .int(Int(pkt.id)),
            "timestamp": .string(ISO8601DateFormatter().string(from: pkt.timestamp)),
            "interface": .string(pkt.interface),
            "protocol": .string(pkt.protocolKind.displayLabel),
            "source": .string(pkt.sourceAddress),
            "destination": .string(pkt.destinationAddress),
            "length": .int(pkt.length),
            "summary": .string(pkt.summary),
            "has_redacted_credentials": .bool(!pkt.redactedByteRanges.isEmpty),
        ]
        if let sMac = pkt.sourceMAC { obj["source_mac"] = .string(sMac) }
        if let dMac = pkt.destinationMAC { obj["destination_mac"] = .string(dMac) }
        if includeDetails {
            obj["details"] = .array(pkt.details.map { .object(["field": .string($0.field), "value": .string($0.value)]) })
        }
        if includeHex {
            let dump = redactCredentials
                ? pkt.formattedHexDump()
                : DecodedAppleTalkPacket.formatHexDump(pkt.rawPayload, redactedRanges: [])
            obj["hex_dump"] = .string(dump)
        }
        return .object(obj)
    }

    public nonisolated static func parseHexOrBase64(_ input: String) throws -> Data {
        let stripped = input.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\t", with: "")
            .replacingOccurrences(of: ":", with: "")
        let cleanHex = stripped.hasPrefix("0x") || stripped.hasPrefix("0X") ? String(stripped.dropFirst(2)) : stripped
        let hexChars = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        if !cleanHex.isEmpty && cleanHex.count % 2 == 0 && cleanHex.unicodeScalars.allSatisfy({ hexChars.contains($0) }) {
            var bytes = Data()
            bytes.reserveCapacity(cleanHex.count / 2)
            var idx = cleanHex.startIndex
            while idx < cleanHex.endIndex {
                let next = cleanHex.index(idx, offsetBy: 2)
                guard let byte = UInt8(cleanHex[idx..<next], radix: 16) else { break }
                bytes.append(byte)
                idx = next
            }
            if bytes.count == cleanHex.count / 2 {
                return bytes
            }
        }
        if let b64 = Data(base64Encoded: input.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return b64
        }
        throw AfterTalkMCPError.invalidArgument("Input data must be valid hex or base64 bytes.")
    }

    // MARK: - GUI Stubs (overridden by GUIMCPBackend)

    public func guiGetState(path: String?) async throws -> Value {
        throw AfterTalkMCPError.guiNotAttached
    }

    public func guiDispatch(action: String, params: [String: Value]?) async throws -> Value {
        throw AfterTalkMCPError.guiNotAttached
    }

    public func guiScreenshot(windowID: String?) async throws -> (payload: Value, pngData: Data) {
        throw AfterTalkMCPError.guiNotAttached
    }

    // MARK: - Clean Shutdown

    public func shutdown() async {
        // Stop all managed services cleanly
        let serviceIDs = Array(services.keys)
        for sid in serviceIDs {
            _ = try? await stopService(serviceID: sid, graceSeconds: nil)
        }
        // Stop packet monitor if still running
        packetBuffer.task?.cancel()
        packetBuffer.task = nil
        packetBuffer.isCapturing = false

        // Stop P2P manager if started
        if let p2p = p2pManager, p2pStarted {
            await p2p.stop()
            p2pStarted = false
        }

        // Unmount any FUSE sessions on Linux
        #if os(Linux)
        for (_, m) in fuseMounts {
            m.session.stop()
            m.task.cancel()
            try? await m.client.closeVolume(m.volumeID)
            await m.client.disconnect()
        }
        fuseMounts.removeAll()
        #endif

        // Close all AFP sessions cleanly (CloseSess)
        let sessionIDs = Array(sessions.keys)
        for sid in sessionIDs {
            _ = try? await disconnectAFP(sessionID: sid)
        }

        // Close all ANA / ARD remote sessions cleanly (`0x7D02`)
        await closeAllANASessions()
    }
}

/// Thread-safe recorder capturing received virtual printer jobs for MCP inspection.
final class PrintJobRecorder: @unchecked Sendable {
    struct Entry: Codable, Sendable {
        let id: String
        let title: String
        let source: String
        let byteCount: Int
        let outputDetail: String
        let receivedAt: Date
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(title: String, source: String, byteCount: Int, outputDetail: String) {
        lock.withLock {
            entries.insert(
                Entry(
                    id: UUID().uuidString,
                    title: title,
                    source: source,
                    byteCount: byteCount,
                    outputDetail: outputDetail,
                    receivedAt: Date()
                ),
                at: 0
            )
            if entries.count > 100 {
                entries.removeLast(entries.count - 100)
            }
        }
    }

    func list() -> [Entry] {
        lock.withLock { entries }
    }
}
#endif
