// TalkCommand.swift
// AfterTalkCLI
//
// AppleTalk network operations (discovery, address resolution)

import ArgumentParser
import Dispatch
import Foundation
import AppleTalkCore
import AFPProtocol
import AFPSession
import Shared

// MARK: - Talk Command (AppleTalk operations)

struct TalkCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "talk",
        abstract: "AppleTalk network operations",
        subcommands: [Discover.self, Zones.self, Resolve.self, Ping.self, Sniff.self]
    )

    @OptionGroup var root: AFTCommand

    @Option(name: [.short, .long], help: "Ethernet interface (default: system default route)")
    var interface: String?

    @Flag(name: .long, help: "Use zero-privilege LocalTalk over UDP (239.192.76.84:1954)")
    var ltoudp: Bool = false

    @Option(name: .long, help: "LToUDP multicast group[:port] (default: 239.192.76.84:1954)")
    var ltoudpGroup: String?

    @Option(name: .long, help: "AURP tunnel peer host[:port] (default port: 387)")
    var aurp: String?

    @Option(name: .long, help: "Local UDP port for AURP peering (default: 387)")
    var aurpLocalPort: UInt16 = AURPConstants.defaultPort

    @Option(name: .long, help: "TashTalk USB serial device path (e.g. /dev/cu.usbserial-... or /dev/ttyUSB0)")
    var serialDevice: String?

    @Option(name: .long, help: "Transport: ethertalk, ltoudp, tashtalk, or aurp")
    var transport: String?

    /// Resolve the interface to use, preferring explicit option, then default route.
    func resolveInterface() -> String {
        if let explicit = interface {
            return explicit
        }
        return NetworkInterfaces.defaultEthernetInterface()
    }

    /// Create NetworkTransport from options
    func resolveTransport() -> NetworkTransport {
        if let aurpSpec = aurp, let parsed = AURPConstants.parseSpec(aurpSpec) {
            return .aurp(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: aurpLocalPort
            )
        }
        if let dev = serialDevice, !dev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let path = TashTalkConstants.parseSpec(dev) ?? dev.trimmingCharacters(in: .whitespacesAndNewlines)
            return .tashTalk(device: path)
        }
        if transport?.lowercased() == "tashtalk" {
            let candidate = interface.flatMap { TashTalkConstants.parseSpec($0) ?? $0 }
                ?? SerialPortDiscovery.availableDevices().first?.path
                ?? ""
            return .tashTalk(device: candidate)
        }
        if let explicitIface = interface, TashTalkConstants.isTashTalkInterface(explicitIface),
           let devPath = TashTalkConstants.parseSpec(explicitIface) {
            return .tashTalk(device: devPath)
        }
        if ltoudp || ltoudpGroup != nil || transport?.lowercased() == "ltoudp" {
            if let spec = ltoudpGroup, let parsed = LToUDPConstants.parseSpec(spec) {
                return .ltoUDP(group: parsed.group, port: parsed.port)
            }
            return .ltoUDP()
        }
        return .etherTalk(interface: resolveInterface())
    }

    // MARK: - Discover Subcommand

    struct Discover: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "discover",
            abstract: "Discover AppleTalk entities via NBP (AFPServer by default, or --type / --all) and optional SLP"
        )

        @OptionGroup var parent: TalkCommand

        @Option(name: .long, help: "NBP zone filter (default: '*' for local zone; omit with --all or --type = to query all zones)")
        var zone: String?

        @Option(name: .long, help: "NBP object name filter (default: '=')")
        var name: String = "="

        @Option(name: .long, help: "NBP entity type filter (default: 'AFPServer'; use '=' for all entity types)")
        var type: String?

        @Flag(name: .long, help: "Discover all NBP entity types (=:=) across all discovered zones")
        var all: Bool = false

        @Flag(name: .long, help: "Discover AFP-over-TCP servers via SLP (UDP 427) instead of AppleTalk NBP")
        var slp: Bool = false

        @Flag(name: .long, help: "Include AFP-over-TCP servers discovered via SLP (UDP 427) alongside NBP")
        var includeSLP: Bool = false

        @Option(name: .long, help: "SLP scope to query (default: 'DEFAULT')")
        var slpScope: String = SLPConstants.defaultScope

        @Option(name: .long, help: "Discovery timeout in seconds (default: 3.0)")
        var timeout: Double = 3.0

        @Flag(name: .long, help: "Continuously watch for entities appearing/disappearing")
        var watch: Bool = false

        func validate() throws {
            guard timeout.isFinite && timeout > 0 && timeout <= 3600 else {
                throw ValidationError("--timeout must be a finite number greater than 0 and at most 3600 seconds.")
            }
        }

        private var timeoutDuration: Duration {
            let ms = max(250, Int((timeout * 1000.0).rounded()))
            return .milliseconds(ms)
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let slpOnly = slp || parent.transport?.lowercased() == "slp"
            if slpOnly {
                if watch {
                    try await runSLPWatch()
                } else {
                    try await runSLPDiscoverOnce()
                }
                return
            }

            let query = NBPDiscoverQuery(
                name: name,
                type: type,
                zone: zone,
                all: all,
                timeout: timeout
            )
            let transport = parent.resolveTransport()
            let (interfaceLabel, interfaceSpec, io) = try makeDiscoveryIO(for: transport)

            try await io.open(interface: interfaceSpec, promiscuous: true)
            do {
                if watch {
                    try await runWatch(io: io, interface: interfaceLabel, query: query, includeSLP: includeSLP)
                } else {
                    let lookupMs = max(250, Int((query.timeoutSeconds * 1000.0).rounded()))
                    let (_, inspection) = try await AppleTalkZoneDiscovery.inspectNetwork(
                        interface: interfaceLabel,
                        io: io,
                        replySocket: 0x20,
                        object: query.object,
                        type: query.type,
                        targetZone: query.zone,
                        queryAllZones: query.queryAllZones,
                        probeTimeout: .milliseconds(350),
                        queryTimeout: .milliseconds(900),
                        lookupTimeout: .milliseconds(lookupMs),
                        retryInterval: .seconds(1)
                    )

                    let slpServers: [SLPDiscoveredServer]
                    if includeSLP {
                        let ua = SLPUserAgent()
                        let found = (try? await ua.discoverAFPServers(
                            scopes: [slpScope],
                            timeout: timeoutDuration
                        )) ?? []
                        slpServers = name == "="
                            ? found
                            : found.filter { $0.name.localizedCaseInsensitiveContains(name) }
                    } else {
                        slpServers = []
                    }

                    if inspection.entities.isEmpty && slpServers.isEmpty {
                        if query.isDefaultAFPServerMode {
                            print("No AppleTalk servers found.")
                        } else {
                            let targetZoneDesc = query.queryAllZones ? "all zones" : query.effectiveSingleZone
                            print("No AppleTalk entities matching \(query.object):\(query.type)@\(targetZoneDesc) found.")
                        }
                    } else {
                        if !inspection.entities.isEmpty {
                            print(NBPDiscoverFormatter.formatTable(entities: inspection.entities) {
                                $0.sanitizedForDisplay()
                            })
                        }
                        for server in slpServers {
                            print(formatSLPServer(server))
                        }
                    }
                }
                await io.close()
            } catch {
                await io.close()
                throw error
            }
        }

        private func makeDiscoveryIO(for transport: NetworkTransport) throws -> (label: String, spec: String, io: AppleTalkDatagramIO) {
            switch transport {
            case .tcp:
                throw ServiceFactoryError.discoveryNotSupported
            case .etherTalk(let iface):
                let spec = parent.root.globalOptions.receiveInterface.map { "\(iface),\($0)" } ?? iface
                #if os(macOS)
                if parent.root.globalOptions.mode == .xpc {
                    return (iface, spec, XPCDDPDatagramIO(socket: 0x20))
                }
                return (iface, spec, LocalAppleTalkService())
                #else
                return (iface, spec, LocalAppleTalkService())
                #endif
            case .ltoUDP(let group, let port):
                let label = LToUDPConstants.interfaceString(group: group, port: port)
                return (label, label, LToUDPService(group: group, port: port))
            case .aurp(let peerHost, let peerPort, let localPort):
                let label = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                return (label, label, AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort))
            case .tashTalk(let device):
                let label = TashTalkConstants.interfaceString(device: device)
                return (label, label, TashTalkService(devicePath: device))
            }
        }

        private func runSLPDiscoverOnce() async throws {
            let ua = SLPUserAgent()
            let servers = try await ua.discoverAFPServers(
                scopes: [slpScope],
                timeout: timeoutDuration
            )
            let filtered: [SLPDiscoveredServer]
            if name != "=" {
                filtered = servers.filter { $0.name.localizedCaseInsensitiveContains(name) }
            } else {
                filtered = servers
            }
            if filtered.isEmpty {
                print("No SLP AFP-over-TCP servers found.")
            } else {
                for server in filtered {
                    print(formatSLPServer(server))
                }
            }
        }

        private func runSLPWatch() async throws {
            let ua = SLPUserAgent()
            let queryTimeout = timeoutDuration
            print("Watching for SLP AFP-over-TCP servers... (Ctrl+C to stop)\n")
            while !Task.isCancelled {
                let servers = (try? await ua.discoverAFPServers(
                    scopes: [slpScope],
                    timeout: queryTimeout
                )) ?? []
                let filtered: [SLPDiscoveredServer]
                if name != "=" {
                    filtered = servers.filter { $0.name.localizedCaseInsensitiveContains(name) }
                } else {
                    filtered = servers
                }
                print("\u{1B}[2J\u{1B}[H", terminator: "")
                print("Watching for SLP AFP-over-TCP servers... (Ctrl+C to stop)\n")
                if filtered.isEmpty {
                    print("(no servers found)")
                } else {
                    for server in filtered {
                        print(formatSLPServer(server))
                    }
                }
                try? FileHandle.standardOutput.synchronize()
                try await Task.sleep(for: .seconds(3))
            }
        }

        private func formatSLPServer(_ server: SLPDiscoveredServer) -> String {
            let addr = server.port == SLPConstants.defaultAFPPort
                ? "afp://\(server.host)"
                : "afp://\(server.host):\(server.port)"
            let ver = server.slpVersion == .v1 ? "SLPv1" : "SLPv2"
            return "\(server.name.sanitizedForDisplay())  \(addr)  [\(ver)]"
        }

        private actor WatchRenderState {
            var entities: [NBPZoneEntity] = []
            var slpServers: [SLPDiscoveredServer] = []
            let scopeDesc: String
            let includeSLP: Bool

            init(scopeDesc: String, includeSLP: Bool) {
                self.scopeDesc = scopeDesc
                self.includeSLP = includeSLP
            }

            func updateNBP(_ current: [NBPZoneEntity]) {
                entities = current
                render()
            }

            func updateSLP(_ servers: [SLPDiscoveredServer]) {
                slpServers = servers
                render()
            }

            private func render() {
                let header = includeSLP
                    ? "Watching for AppleTalk & SLP entities [\(scopeDesc)]... (Ctrl+C to stop)\n"
                    : "Watching for AppleTalk entities [\(scopeDesc)]... (Ctrl+C to stop)\n"
                print("\u{1B}[2J\u{1B}[H", terminator: "")
                print(header)
                if entities.isEmpty && slpServers.isEmpty {
                    print("No matching entities seen yet.")
                } else {
                    if !entities.isEmpty {
                        print(NBPDiscoverFormatter.formatTable(entities: entities) {
                            $0.sanitizedForDisplay()
                        })
                    }
                    for server in slpServers {
                        let addr = server.port == SLPConstants.defaultAFPPort
                            ? "afp://\(server.host)"
                            : "afp://\(server.host):\(server.port)"
                        let ver = server.slpVersion == .v1 ? "SLPv1" : "SLPv2"
                        print("\(server.name.sanitizedForDisplay())  \(addr)  [\(ver)]")
                    }
                }
                try? FileHandle.standardOutput.synchronize()
            }
        }

        private func runWatch(io: AppleTalkDatagramIO, interface: String, query: NBPDiscoverQuery, includeSLP: Bool) async throws {
            let (localAddress, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: interface,
                io: io,
                replySocket: 0x20,
                fetchZoneList: query.queryAllZones,
                probeTimeout: .milliseconds(350),
                queryTimeout: .milliseconds(900)
            )

            let scopeDesc = query.queryAllZones
                ? "\(query.object):\(query.type) (all zones)"
                : "\(query.object):\(query.type)@\(query.effectiveSingleZone)"
            let renderState = WatchRenderState(scopeDesc: scopeDesc, includeSLP: includeSLP)
            let header = includeSLP
                ? "Watching for AppleTalk & SLP entities [\(scopeDesc)]... (Ctrl+C to stop)\n"
                : "Watching for AppleTalk entities [\(scopeDesc)]... (Ctrl+C to stop)\n"
            print(header)
            try? FileHandle.standardOutput.synchronize()

            let slpTask: Task<Void, Never>?
            if includeSLP {
                let scope = slpScope
                let queryTimeout = timeoutDuration
                let nameFilter = name
                slpTask = Task {
                    let ua = SLPUserAgent()
                    while !Task.isCancelled {
                        let found = (try? await ua.discoverAFPServers(
                            scopes: [scope],
                            timeout: queryTimeout
                        )) ?? []
                        let filtered = nameFilter == "="
                            ? found
                            : found.filter { $0.name.localizedCaseInsensitiveContains(nameFilter) }
                        await renderState.updateSLP(filtered)
                        try? await Task.sleep(for: .seconds(5))
                    }
                }
            } else {
                slpTask = nil
            }
            defer { slpTask?.cancel() }

            var activeRouter = discovery.router
            var activeZones = discovery.zones
            var lastSeen: [String: (entity: NBPZoneEntity, seenAt: Date)] = [:]
            let lookupMs = max(250, Int((query.timeoutSeconds * 1000.0).rounded()))
            let retryMs = max(250, min(1000, lookupMs / 2))
            let expiryWindow = max(12.0, query.timeoutSeconds * 3.0)

            while !Task.isCancelled {
                let batch = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
                    io: io,
                    localAddress: localAddress,
                    replySocket: 0x20,
                    router: activeRouter,
                    zones: activeZones,
                    object: query.object,
                    type: query.type,
                    targetZone: query.queryAllZones ? nil : query.zone,
                    interface: interface,
                    timeout: .milliseconds(lookupMs),
                    retryInterval: .milliseconds(retryMs)
                )

                let now = Date()
                for entity in batch {
                    lastSeen[entity.id] = (entity, now)
                }
                lastSeen = lastSeen.filter { now.timeIntervalSince($0.value.seenAt) <= expiryWindow }

                // Periodically refresh zone list if routed and sweeping all zones
                if query.queryAllZones, let router = activeRouter {
                    let refreshed = await AppleTalkZoneDiscovery.fetchZones(
                        from: router,
                        io: io,
                        replySocket: 0x20,
                        timeout: .milliseconds(600)
                    )
                    if let updatedRouter = refreshed.router {
                        activeRouter = updatedRouter
                    }
                    if !refreshed.zones.isEmpty {
                        activeZones = refreshed.zones
                    }
                }

                await renderState.updateNBP(lastSeen.values.map(\.entity))
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    // MARK: - Zones Subcommand

    struct Zones: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "zones",
            abstract: "Discover AppleTalk router and zones via RTMP/ZIP"
        )

        @OptionGroup var parent: TalkCommand

        @Flag(name: .long, help: "List only zones on the local cable (ZIP GetLocalZones)")
        var localOnly: Bool = false

        @Option(name: .long, help: "Discovery timeout in seconds (default: 2.0)")
        var timeout: Double = 2.0

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let transport = parent.resolveTransport()
            let interface: String
            let io: AppleTalkDatagramIO

            switch transport {
            case .tcp:
                throw ServiceFactoryError.discoveryNotSupported
            case .etherTalk(let iface):
                interface = iface
                #if os(macOS)
                if parent.root.globalOptions.mode == .xpc {
                    io = XPCDDPDatagramIO(socket: 0x20)
                } else {
                    io = LocalAppleTalkService()
                }
                #else
                io = LocalAppleTalkService()
                #endif
            case .ltoUDP(let group, let port):
                interface = LToUDPConstants.interfaceString(group: group, port: port)
                io = LToUDPService(group: group, port: port)
            case .aurp(let peerHost, let peerPort, let localPort):
                interface = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                io = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
            case .tashTalk(let device):
                interface = TashTalkConstants.interfaceString(device: device)
                io = TashTalkService(devicePath: device)
            }

            let interfaceSpec: String
            if case .etherTalk = transport, let rx = parent.root.globalOptions.receiveInterface {
                interfaceSpec = "\(interface),\(rx)"
            } else {
                interfaceSpec = interface
            }

            try await io.open(interface: interfaceSpec, promiscuous: true)
            do {
                let probeMs = max(250, Int((timeout * 350.0).rounded()))
                let queryMs = max(600, Int((timeout * 650.0).rounded()))
                let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: interface,
                    io: io,
                    replySocket: 0x20,
                    fetchZoneList: true,
                    localOnlyZones: localOnly,
                    probeTimeout: .milliseconds(probeMs),
                    queryTimeout: .milliseconds(queryMs)
                )
                await io.close()

                guard let router = discovery.router else {
                    print("No AppleTalk router found (no zones on local network; local address \(localAddr.network).\(localAddr.node)).")
                    return
                }

                print("Router:  \(router.address.network).\(router.address.node) (\(router.isExtended ? "Phase 2 extended" : "Phase 1"))")
                print("Network: \(router.networkRange.start)-\(router.networkRange.end) (local \(localAddr.network).\(localAddr.node))")
                if let myZone = discovery.myZone {
                    print("My Zone: \(myZone.sanitizedForDisplay())")
                }

                if discovery.zones.isEmpty {
                    print("Zones:   (none)")
                } else {
                    let heading = localOnly ? "Local Zones" : "Zones"
                    print("\(heading) (\(discovery.zones.count)):")
                    for zone in discovery.zones {
                        let isMine = discovery.myZone.map { AppleTalkNameCodec.equalsCaseInsensitive($0, zone) } ?? false
                        let marker = isMine ? "*" : " "
                        print("  \(marker) \(zone.sanitizedForDisplay())")
                    }
                }
            } catch {
                await io.close()
                throw error
            }
        }
    }

    // MARK: - Resolve Subcommand

    struct Resolve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "resolve",
            abstract: "Resolve NBP name or AppleTalk address to MAC via AARP"
        )

        @OptionGroup var parent: TalkCommand

        @Argument(help: "NBP name (e.g., Mac9) or AppleTalk address (e.g., 65280.128.250)")
        var target: String

        @Option(name: .long, help: "Local AppleTalk node ID (default: 1)")
        var localNode: UInt8 = 1

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let transport = parent.resolveTransport()
            if case .ltoUDP(let group, let port) = transport {
                let spec = LToUDPConstants.interfaceString(group: group, port: port)
                let io = LToUDPService(group: group, port: port, preferredNode: localNode == 1 ? nil : localNode)
                try await io.open(interface: spec, promiscuous: true)
                do {
                    try await runResolveNBPOnly(io: io, spec: spec, label: "LToUDP")
                    await io.close()
                } catch {
                    await io.close()
                    throw error
                }
                return
            }
            if case .aurp(let peerHost, let peerPort, let localPort) = transport {
                let spec = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                let io = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                try await io.open(interface: spec, promiscuous: true)
                do {
                    try await runResolveNBPOnly(io: io, spec: spec, label: "AURP \(peerHost):\(peerPort)")
                    await io.close()
                } catch {
                    await io.close()
                    throw error
                }
                return
            }
            if case .tashTalk(let device) = transport {
                let spec = TashTalkConstants.interfaceString(device: device)
                let io = TashTalkService(devicePath: device, preferredNode: localNode == 1 ? nil : localNode)
                try await io.open(interface: spec, promiscuous: true)
                do {
                    try await runResolveNBPOnly(io: io, spec: spec, label: "TashTalk \(device)")
                    await io.close()
                } catch {
                    await io.close()
                    throw error
                }
                return
            }

            let iface = parent.resolveInterface()

            let io = LocalAppleTalkService()
            try await io.open(interface: iface, promiscuous: true)
            do {
                try await runResolve(io: io, iface: iface)
                await io.close()
            } catch {
                await io.close()
                throw error
            }
        }

        private func runResolveNBPOnly(io: AppleTalkDatagramIO, spec: String, label: String) async throws {
            if let address = try? AddressParser.parseAddress(target) {
                print("\(address.network).\(address.node).\(address.socket) (\(label); no AARP MAC)")
                return
            }
            let (object, type, zone) = parseNBPName(target)
            let nbpName = "\(object):\(type)@\(zone)"
            if target != nbpName {
                print("\(target) -> \(nbpName)")
            }
            let (localAddress, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: spec,
                io: io,
                replySocket: 0x20,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )
            let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                io: io,
                localAddress: localAddress,
                replySocket: 0x20,
                router: discovery.router,
                object: object,
                type: type,
                zone: zone,
                timeout: .seconds(3),
                retryInterval: .seconds(1)
            )
            guard let tuple = tuples.first else {
                print("\(nbpName) -> (not found)")
                return
            }
            print("\(nbpName) -> \(tuple.network).\(tuple.node).\(tuple.socket)")
        }

        private func runResolve(io: LocalAppleTalkService, iface: String) async throws {

            // Determine if this is an NBP name or AppleTalk address
            let parsedAddress: AppleTalkAddress
            let displayAddress: String

            // Try to parse as AppleTalk address first (net.node or net.node.socket)
            if let address = try? AddressParser.parseAddress(target) {
                parsedAddress = address
                displayAddress = target
                if address.network != 0 && !(0xFF00...0xFFFE).contains(address.network) {
                    _ = try? await AppleTalkZoneDiscovery.acquireRoutedAddress(
                        interface: iface,
                        io: io,
                        replySocket: 0x20,
                        fetchZoneList: false,
                        probeTimeout: .milliseconds(300)
                    )
                } else {
                    try await io.setLocalAddress(network: parsedAddress.network, node: localNode)
                }
            } else {
                // Treat as NBP name (object, object:type, object:type:zone, or object:type@zone)
                let (object, type, zone) = parseNBPName(target)
                let nbpName = "\(object):\(type)@\(zone)"

                // Show the full NBP name if it differs from input
                if target != nbpName {
                    print("\(target) -> \(nbpName)")
                }

                // Acquire local address and discover any local AppleTalk router for BrRq
                let (acquired, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: iface,
                    io: io,
                    replySocket: 0x20,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )
                var localAddress = acquired
                if localNode != 1 {
                    localAddress = AppleTalkAddress(network: localAddress.network, node: localNode, socket: 0)
                    try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)
                }

                let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                    io: io,
                    localAddress: localAddress,
                    replySocket: 0x20,
                    router: discovery.router,
                    object: object,
                    type: type,
                    zone: zone,
                    timeout: .seconds(3),
                    retryInterval: .seconds(1)
                )

                guard let tuple = tuples.first else {
                    print("\(nbpName) -> (not found)")
                    return
                }

                parsedAddress = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                displayAddress = "\(tuple.network).\(tuple.node).\(tuple.socket)"
                print("\(nbpName) -> \(displayAddress)")
            }

            // Try to resolve with 2 second timeout
            if let mac = try await io.resolveMACAddress(for: parsedAddress, timeoutSeconds: 2.0) {
                print("\(displayAddress) -> \(mac)")
            } else {
                print("\(displayAddress) -> (timeout)")
            }
        }

        /// Parse NBP name in format "object:type@zone", "object:type:zone", or "object:type" (zone defaults to "*")
        private func parseNBPName(_ name: String) -> (object: String, type: String, zone: String) {
            if let atIndex = name.lastIndex(of: "@") {
                let left = String(name[..<atIndex])
                let zone = String(name[name.index(after: atIndex)...])
                let parts = left.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                let object = parts.count > 0 && !parts[0].isEmpty ? String(parts[0]) : "="
                let type = parts.count > 1 && !parts[1].isEmpty ? String(parts[1]) : "AFPServer"
                return (object, type, zone.isEmpty ? "*" : zone)
            }
            let parts = name.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            let object = parts.count > 0 ? String(parts[0]) : "="
            let type = parts.count > 1 ? String(parts[1]) : "AFPServer"
            let zone = parts.count > 2 ? String(parts[2]) : "*"
            return (object, type, zone)
        }
    }

    // MARK: - Ping Subcommand (AEP)

    struct Ping: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "ping",
            abstract: "Send AppleTalk Echo Protocol (AEP) requests to a node or NBP entity"
        )

        @OptionGroup var parent: TalkCommand

        @Argument(help: "AppleTalk address (net.node or net.node.socket) or NBP name (e.g., Mac7 or Mac7:AFPServer@*)")
        var target: String

        @Option(name: [.short, .long], help: "Number of echo requests to send (default: 4; 0 for unlimited)")
        var count: Int = 4

        @Option(name: .long, help: "Interval between echo requests in seconds (default: 1.0)")
        var interval: Double = 1.0

        @Option(name: [.short, .long], help: "Echo data payload size in bytes, 0-585 (default: 32)")
        var size: Int = AEPConstants.defaultPingPayloadSize

        @Option(name: [.short, .long], help: "Reply timeout per request in seconds (default: 2.0)")
        var timeout: Double = 2.0

        @Option(name: .long, help: "Local AppleTalk node ID override (1-254, optional)")
        var localNode: UInt8?

        func validate() throws {
            if count < 0 {
                throw ValidationError("--count must be 0 (unlimited) or a positive integer.")
            }
            if interval < 0 || !interval.isFinite {
                throw ValidationError("--interval must be a non-negative number of seconds.")
            }
            if timeout <= 0 || !timeout.isFinite {
                throw ValidationError("--timeout must be a positive number of seconds.")
            }
            if !(0...AEPConstants.maxDataSize).contains(size) {
                throw ValidationError("--size must be between 0 and \(AEPConstants.maxDataSize) bytes (DDP maximum is \(DDPConstants.maxPayloadSize) bytes including the 1-byte AEP function code).")
            }
            if let localNode, localNode == 0 || localNode == 0xFF {
                throw ValidationError("--local-node must be between 1 and 254.")
            }
            if AEPPingTarget.parse(target) == nil {
                throw ValidationError("Invalid target '\(target)'. Use net.node, net.node.socket, or an NBP name (e.g., Mac7 or Mac7:AFPServer@*).")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            guard let parsedTarget = AEPPingTarget.parse(target) else {
                throw ValidationError("Invalid target '\(target)'.")
            }

            let clientSocket = AEPConstants.defaultClientSocket
            let transport = parent.resolveTransport()
            let interfaceLabel: String
            let interfaceSpec: String
            let io: AppleTalkDatagramIO

            switch transport {
            case .tcp:
                throw ServiceFactoryError.discoveryNotSupported
            case .etherTalk(let iface):
                interfaceLabel = iface
                interfaceSpec = parent.root.globalOptions.receiveInterface.map { "\(iface),\($0)" } ?? iface
                #if os(macOS)
                if parent.root.globalOptions.mode == .xpc {
                    io = XPCDDPDatagramIO(socket: clientSocket)
                } else {
                    io = LocalAppleTalkService()
                }
                #else
                io = LocalAppleTalkService()
                #endif
            case .ltoUDP(let group, let port):
                interfaceLabel = LToUDPConstants.interfaceString(group: group, port: port)
                interfaceSpec = interfaceLabel
                io = LToUDPService(group: group, port: port, preferredNode: localNode)
            case .aurp(let peerHost, let peerPort, let localPort):
                interfaceLabel = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                interfaceSpec = interfaceLabel
                io = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
            case .tashTalk(let device):
                interfaceLabel = TashTalkConstants.interfaceString(device: device)
                interfaceSpec = interfaceLabel
                io = TashTalkService(devicePath: device, preferredNode: localNode)
            }

            try await io.open(interface: interfaceSpec, promiscuous: true)
            do {
                let (acquiredAddress, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: interfaceLabel,
                    io: io,
                    replySocket: clientSocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )

                var localAddress = acquiredAddress
                if let explicitNode = localNode, !(io is any AppleTalkSelfAddressingIO) {
                    localAddress = AppleTalkAddress(network: localAddress.network, node: explicitNode, socket: 0)
                    try await io.setLocalAddress(network: localAddress.network, node: explicitNode)
                }

                let (resolvedAddress, resolvedNBPName) = try await AEPPingClient.resolveTarget(
                    parsedTarget,
                    io: io,
                    localAddress: localAddress,
                    replySocket: clientSocket,
                    router: discovery.router,
                    timeout: .seconds(3)
                )

                let headerTarget: String
                if let nbp = resolvedNBPName {
                    headerTarget = "\(nbp.sanitizedForDisplay()) (\(resolvedAddress))"
                } else {
                    headerTarget = "\(resolvedAddress)"
                }
                print("PING \(headerTarget): \(size) data bytes (\(size + 1) DDP bytes)")
                fflush(nil)

                let config = AEPPingConfiguration(
                    count: count == 0 ? nil : count,
                    interval: Self.duration(fromSeconds: interval),
                    timeout: Self.duration(fromSeconds: timeout),
                    payloadSize: size,
                    sourceSocket: clientSocket
                )

                let client = AEPPingClient(io: io)
                let replies = try await runPingWithSignalHandling(
                    client: client,
                    target: resolvedAddress,
                    configuration: config
                )

                await io.close()

                let stats = AEPPingStatistics(target: resolvedAddress, replies: replies)
                printSummary(stats)
                fflush(nil)

                if stats.received == 0 {
                    throw ExitCode(1)
                }
            } catch {
                await io.close()
                throw error
            }
        }

        private func runPingWithSignalHandling(
            client: AEPPingClient,
            target: AppleTalkAddress,
            configuration: AEPPingConfiguration
        ) async throws -> [AEPPingReply] {
            let task = Task<[AEPPingReply], Error> {
                var collected: [AEPPingReply] = []
                for try await reply in client.pingStream(target: target, configuration: configuration) {
                    collected.append(reply)
                    if let responder = reply.responder, let rttMs = reply.roundTripMilliseconds {
                        print("\(reply.ddpPayloadSize) bytes from \(responder): aep_seq=\(reply.sequence) time=\(String(format: "%.2f", rttMs)) ms")
                    } else {
                        print("Request timeout for aep_seq \(reply.sequence)")
                    }
                    fflush(nil)
                }
                return collected
            }

            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            sigInt.setEventHandler { task.cancel() }
            sigTerm.setEventHandler { task.cancel() }
            sigInt.resume()
            sigTerm.resume()
            defer {
                sigInt.cancel()
                sigTerm.cancel()
                signal(SIGINT, SIG_DFL)
                signal(SIGTERM, SIG_DFL)
            }

            return try await task.value
        }

        private func printSummary(_ stats: AEPPingStatistics) {
            print("")
            print("--- \(stats.target) aep ping statistics ---")
            print("\(stats.transmitted) packets transmitted, \(stats.received) packets received, \(String(format: "%.1f", stats.packetLossPercent))% packet loss")
            if let minMs = stats.minRTTMilliseconds,
               let avgMs = stats.avgRTTMilliseconds,
               let maxMs = stats.maxRTTMilliseconds {
                print("round-trip min/avg/max = \(String(format: "%.2f", minMs))/\(String(format: "%.2f", avgMs))/\(String(format: "%.2f", maxMs)) ms")
            }
        }

        private static func duration(fromSeconds seconds: Double) -> Duration {
            .nanoseconds(Int64((seconds * 1_000_000_000.0).rounded()))
        }
    }

    // MARK: - Sniff Subcommand

    struct Sniff: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "sniff",
            abstract: "Live AppleTalk packet sniffer and protocol dissector"
        )

        @OptionGroup var parent: TalkCommand

        @Option(name: .long, help: "Comma-separated protocol filter (aarp,rtmp,zip,nbp,atp,asp,pap,aep,adsp,ddp)")
        var filter: String?

        @Option(name: [.short, .long], help: "Stop after capturing N matching packets")
        var count: Int?

        @Flag(name: .long, help: "Print formatted hex and ASCII payload dump for each packet")
        var hex: Bool = false

        func validate() throws {
            if let count, count <= 0 {
                throw ValidationError("--count must be a positive integer.")
            }
            if let filter {
                let (_, invalid) = AppleTalkPacketProtocol.parseFilterList(filter)
                if !invalid.isEmpty {
                    let valid = AppleTalkPacketProtocol.allCases.map(\.rawValue).joined(separator: ",")
                    throw ValidationError("Unknown protocol(s) in --filter: \(invalid.joined(separator: ", ")). Valid values: \(valid)")
                }
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let allowedProtocols: Set<AppleTalkPacketProtocol>
            if let filter {
                allowedProtocols = AppleTalkPacketProtocol.parseFilterList(filter).protocols
            } else {
                allowedProtocols = []
            }

            let transport = parent.resolveTransport()
            let timeFormatter = DateFormatter()
            timeFormatter.dateFormat = "HH:mm:ss.SSS"

            let interfaceLabel: String
            switch transport {
            case .tcp:
                throw ServiceFactoryError.discoveryNotSupported
            case .etherTalk(let iface):
                interfaceLabel = iface
                let interfaceSpec = parent.root.globalOptions.receiveInterface != nil
                    ? "\(iface),\(parent.root.globalOptions.receiveInterface!)"
                    : iface

                #if os(macOS)
                if parent.root.globalOptions.mode == .xpc {
                    let io = XPCDDPDatagramIO(socket: 0x20)
                    try await io.open(interface: interfaceSpec, promiscuous: true)
                    printHeader(interface: interfaceLabel, mode: "DDP via Helper", filter: allowedProtocols)
                    do {
                        try await runDatagramLoop(
                            io: io,
                            interface: interfaceLabel,
                            allowedProtocols: allowedProtocols,
                            timeFormatter: timeFormatter
                        )
                        await io.close()
                    } catch {
                        await io.close()
                        throw error
                    }
                    return
                }
                #endif

                let localIO = LocalAppleTalkService()
                try await localIO.open(interface: interfaceSpec, promiscuous: true)
                printHeader(interface: interfaceLabel, mode: "raw EtherTalk frames", filter: allowedProtocols)
                do {
                    try await runFrameLoop(
                        io: localIO,
                        interface: interfaceLabel,
                        allowedProtocols: allowedProtocols,
                        timeFormatter: timeFormatter
                    )
                    await localIO.close()
                } catch {
                    await localIO.close()
                    throw error
                }

            case .ltoUDP(let group, let port):
                interfaceLabel = LToUDPConstants.interfaceString(group: group, port: port)
                let io = LToUDPService(group: group, port: port)
                try await io.open(interface: interfaceLabel, promiscuous: true)
                printHeader(interface: interfaceLabel, mode: "LocalTalk over UDP DDP", filter: allowedProtocols)
                do {
                    try await runDatagramLoop(
                        io: io,
                        interface: interfaceLabel,
                        allowedProtocols: allowedProtocols,
                        timeFormatter: timeFormatter
                    )
                    await io.close()
                } catch {
                    await io.close()
                    throw error
                }

            case .aurp(let peerHost, let peerPort, let localPort):
                interfaceLabel = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                let io = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                try await io.open(interface: interfaceLabel, promiscuous: true)
                printHeader(interface: interfaceLabel, mode: "AURP tunnel DDP", filter: allowedProtocols)
                do {
                    try await runDatagramLoop(
                        io: io,
                        interface: interfaceLabel,
                        allowedProtocols: allowedProtocols,
                        timeFormatter: timeFormatter
                    )
                    await io.close()
                } catch {
                    await io.close()
                    throw error
                }

            case .tashTalk(let device):
                interfaceLabel = TashTalkConstants.interfaceString(device: device)
                let io = TashTalkService(devicePath: device)
                try await io.open(interface: interfaceLabel, promiscuous: true)
                printHeader(interface: interfaceLabel, mode: "TashTalk LocalTalk DDP", filter: allowedProtocols)
                do {
                    try await runDatagramLoop(
                        io: io,
                        interface: interfaceLabel,
                        allowedProtocols: allowedProtocols,
                        timeFormatter: timeFormatter
                    )
                    await io.close()
                } catch {
                    await io.close()
                    throw error
                }
            }
        }

        private func printHeader(interface: String, mode: String, filter: Set<AppleTalkPacketProtocol>) {
            let filterDesc = filter.isEmpty
                ? "all"
                : filter.map(\.displayLabel).sorted().joined(separator: ",")
            print("Sniffing AppleTalk on \(interface) (\(mode), filter: \(filterDesc))... (Ctrl+C to stop)")
            print("TIME          PROTO  SRC -> DST                        SUMMARY")
            try? FileHandle.standardOutput.synchronize()
        }

        private func runFrameLoop(
            io: LocalAppleTalkService,
            interface: String,
            allowedProtocols: Set<AppleTalkPacketProtocol>,
            timeFormatter: DateFormatter
        ) async throws {
            var nextID: UInt64 = 1
            var matched = 0

            while !Task.isCancelled {
                if let frame = try await io.readFrame() {
                    await io.clearPendingDatagrams()
                    guard let packet = AppleTalkPacketDecoder.decodeFrame(
                        frame,
                        timestamp: Date(),
                        interface: interface,
                        id: nextID
                    ) else {
                        continue
                    }
                    nextID += 1
                    guard allowedProtocols.isEmpty || allowedProtocols.contains(packet.protocolKind) else {
                        continue
                    }
                    printPacket(packet, timeFormatter: timeFormatter)
                    matched += 1
                    if let limit = count, matched >= limit {
                        break
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        }

        private func runDatagramLoop(
            io: AppleTalkDatagramIO,
            interface: String,
            allowedProtocols: Set<AppleTalkPacketProtocol>,
            timeFormatter: DateFormatter
        ) async throws {
            var nextID: UInt64 = 1
            var matched = 0

            while !Task.isCancelled {
                if let datagram = try await io.readDDP() {
                    let packet = AppleTalkPacketDecoder.decodeDatagram(
                        datagram,
                        timestamp: Date(),
                        interface: interface,
                        id: nextID
                    )
                    nextID += 1
                    guard allowedProtocols.isEmpty || allowedProtocols.contains(packet.protocolKind) else {
                        continue
                    }
                    printPacket(packet, timeFormatter: timeFormatter)
                    matched += 1
                    if let limit = count, matched >= limit {
                        break
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
        }

        private func printPacket(_ packet: DecodedAppleTalkPacket, timeFormatter: DateFormatter) {
            let ts = timeFormatter.string(from: packet.timestamp)
            let proto = padRight(packet.protocolKind.displayLabel, to: 5)
            let endpoints = padRight("\(packet.sourceAddress) -> \(packet.destinationAddress)", to: 32)
            print("\(ts)  \(proto)  \(endpoints)  \(packet.summary.sanitizedForDisplay())")
            if hex {
                for line in packet.formattedHexDump().split(separator: "\n", omittingEmptySubsequences: false) {
                    print("    \(line)")
                }
            }
            try? FileHandle.standardOutput.synchronize()
        }

        private func padRight(_ text: String, to width: Int) -> String {
            if text.count >= width { return text }
            return text + String(repeating: " ", count: width - text.count)
        }
    }
}
