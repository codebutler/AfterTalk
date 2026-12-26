// TalkDiscoverCommand.swift
// AfterTalkCLI
//
// AppleTalk NBP/SLP discovery subcommand (`aft talk discover`)

import ArgumentParser
import Dispatch
import Foundation
import AppleTalkCore
import AFPProtocol
import AFPSession
import Shared

extension TalkCommand {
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
}
