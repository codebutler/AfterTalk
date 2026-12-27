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
import AfterTalkClient
import Shared
import Utilities

extension TalkCommand {
    // MARK: - Discover Subcommand

    struct Discover: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "discover",
            abstract: "Discover AppleTalk entities via NBP (AFPServer by default, or --type / --all) and optional SLP / Bonjour"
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

        @Flag(name: .long, help: "Discover AFP-over-TCP servers via Bonjour (_afpovertcp._tcp) instead of AppleTalk NBP")
        var bonjour: Bool = false

        @Flag(name: .long, help: "Include AFP-over-TCP servers discovered via Bonjour (_afpovertcp._tcp) alongside NBP")
        var includeBonjour: Bool = false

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
            let bonjourOnly = bonjour || parent.transport?.lowercased() == "bonjour"
            if slpOnly || bonjourOnly {
                let wantSLP = slpOnly || includeSLP
                let wantBonjour = bonjourOnly || includeBonjour
                if watch {
                    try await runTCPWatch(wantSLP: wantSLP, wantBonjour: wantBonjour)
                } else {
                    try await runTCPDiscoverOnce(wantSLP: wantSLP, wantBonjour: wantBonjour)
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
                    try await runWatch(
                        io: io,
                        interface: interfaceLabel,
                        query: query,
                        includeSLP: includeSLP,
                        includeBonjour: includeBonjour
                    )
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
                        slpServers = filterSLPServers(found)
                    } else {
                        slpServers = []
                    }

                    let bonjourServers: [BonjourDiscoveredAFPServer]
                    if includeBonjour {
                        let found = await AFPServerProber.discoverBonjour(
                            timeout: timeoutDuration,
                            probeServers: true
                        )
                        bonjourServers = filterBonjourServers(found)
                    } else {
                        bonjourServers = []
                    }

                    if inspection.entities.isEmpty && slpServers.isEmpty && bonjourServers.isEmpty {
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
                            print(Self.formatSLPServer(server))
                        }
                        for server in bonjourServers {
                            print(Self.formatBonjourServer(server))
                        }
                    }
                }
                await io.close()
            } catch {
                await io.close()
                throw error
            }
        }

        private func makeDiscoveryIO(for transport: NetworkTransport) throws -> (label: String, spec: String, io: any AppleTalkDatagramIO) {
            let built = try AppleTalkDatagramOpener.make(
                transport: transport,
                mode: parent.root.globalOptions.mode,
                replySocket: 0x20,
                receiveInterface: parent.root.globalOptions.receiveInterface
            )
            return (built.interface, built.openSpec, built.io)
        }

        private func filterSLPServers(_ servers: [SLPDiscoveredServer]) -> [SLPDiscoveredServer] {
            guard name != "=" else { return servers }
            return servers.filter { $0.name.localizedCaseInsensitiveContains(name) }
        }

        private func filterBonjourServers(_ servers: [BonjourDiscoveredAFPServer]) -> [BonjourDiscoveredAFPServer] {
            guard name != "=" else { return servers }
            return servers.filter { server in
                server.serviceName.localizedCaseInsensitiveContains(name)
                    || (server.probe?.preferredDisplayName?.localizedCaseInsensitiveContains(name) ?? false)
            }
        }

        private func runTCPDiscoverOnce(wantSLP: Bool, wantBonjour: Bool) async throws {
            let slpServers: [SLPDiscoveredServer]
            if wantSLP {
                let ua = SLPUserAgent()
                let found = try await ua.discoverAFPServers(
                    scopes: [slpScope],
                    timeout: timeoutDuration
                )
                slpServers = filterSLPServers(found)
            } else {
                slpServers = []
            }

            let bonjourServers: [BonjourDiscoveredAFPServer]
            if wantBonjour {
                let found = await AFPServerProber.discoverBonjour(
                    timeout: timeoutDuration,
                    probeServers: true
                )
                bonjourServers = filterBonjourServers(found)
            } else {
                bonjourServers = []
            }

            if slpServers.isEmpty && bonjourServers.isEmpty {
                let label: String
                if wantSLP && wantBonjour {
                    label = "SLP or Bonjour"
                } else if wantBonjour {
                    label = "Bonjour (_afpovertcp._tcp)"
                } else {
                    label = "SLP"
                }
                print("No \(label) AFP-over-TCP servers found.")
            } else {
                for server in slpServers {
                    print(Self.formatSLPServer(server))
                }
                for server in bonjourServers {
                    print(Self.formatBonjourServer(server))
                }
            }
        }

        private func runTCPWatch(wantSLP: Bool, wantBonjour: Bool) async throws {
            let ua = SLPUserAgent()
            let queryTimeout = timeoutDuration
            let modeLabel: String
            if wantSLP && wantBonjour {
                modeLabel = "SLP & Bonjour"
            } else if wantBonjour {
                modeLabel = "Bonjour (_afpovertcp._tcp)"
            } else {
                modeLabel = "SLP"
            }
            print("Watching for \(modeLabel) AFP-over-TCP servers... (Ctrl+C to stop)\n")
            while !Task.isCancelled {
                let slpFiltered: [SLPDiscoveredServer]
                if wantSLP {
                    let servers = (try? await ua.discoverAFPServers(
                        scopes: [slpScope],
                        timeout: queryTimeout
                    )) ?? []
                    slpFiltered = filterSLPServers(servers)
                } else {
                    slpFiltered = []
                }

                let bonjourFiltered: [BonjourDiscoveredAFPServer]
                if wantBonjour {
                    let servers = await AFPServerProber.discoverBonjour(
                        timeout: queryTimeout,
                        probeServers: true
                    )
                    bonjourFiltered = filterBonjourServers(servers)
                } else {
                    bonjourFiltered = []
                }

                print("\u{1B}[2J\u{1B}[H", terminator: "")
                print("Watching for \(modeLabel) AFP-over-TCP servers... (Ctrl+C to stop)\n")
                if slpFiltered.isEmpty && bonjourFiltered.isEmpty {
                    print("(no servers found)")
                } else {
                    for server in slpFiltered {
                        print(Self.formatSLPServer(server))
                    }
                    for server in bonjourFiltered {
                        print(Self.formatBonjourServer(server))
                    }
                }
                try? FileHandle.standardOutput.synchronize()
                try await Task.sleep(for: .seconds(3))
            }
        }

        private static func formatSLPServer(_ server: SLPDiscoveredServer) -> String {
            let addr = server.port == SLPConstants.defaultAFPPort
                ? "afp://\(server.host)"
                : "afp://\(server.host):\(server.port)"
            let ver = server.slpVersion == .v1 ? "SLPv1" : "SLPv2"
            return "\(server.name.sanitizedForDisplay())  \(addr)  [\(ver)]"
        }

        private static func formatBonjourServer(_ server: BonjourDiscoveredAFPServer) -> String {
            let displayName = (server.probe?.preferredDisplayName ?? server.serviceName).sanitizedForDisplay()
            let addr: String
            if let host = server.host, !host.isEmpty {
                addr = server.port == 548 ? "afp://\(host)" : "afp://\(host):\(server.port)"
            } else {
                addr = "\(server.serviceName).\(server.domain)"
            }
            if let probe = server.probe, !probe.machineType.isEmpty {
                return "\(displayName)  \(addr)  [Bonjour · \(probe.machineType.sanitizedForDisplay())]"
            }
            return "\(displayName)  \(addr)  [Bonjour]"
        }

        private actor WatchRenderState {
            var entities: [NBPZoneEntity] = []
            var slpServers: [SLPDiscoveredServer] = []
            var bonjourServers: [BonjourDiscoveredAFPServer] = []
            let scopeDesc: String
            let includeSLP: Bool
            let includeBonjour: Bool

            init(scopeDesc: String, includeSLP: Bool, includeBonjour: Bool) {
                self.scopeDesc = scopeDesc
                self.includeSLP = includeSLP
                self.includeBonjour = includeBonjour
            }

            func updateNBP(_ current: [NBPZoneEntity]) {
                entities = current
                render()
            }

            func updateSLP(_ servers: [SLPDiscoveredServer]) {
                slpServers = servers
                render()
            }

            func updateBonjour(_ servers: [BonjourDiscoveredAFPServer]) {
                bonjourServers = servers
                render()
            }

            private func render() {
                var sources = ["AppleTalk"]
                if includeSLP { sources.append("SLP") }
                if includeBonjour { sources.append("Bonjour") }
                let header = "Watching for \(sources.joined(separator: " & ")) entities [\(scopeDesc)]... (Ctrl+C to stop)\n"
                print("\u{1B}[2J\u{1B}[H", terminator: "")
                print(header)
                if entities.isEmpty && slpServers.isEmpty && bonjourServers.isEmpty {
                    print("No matching entities seen yet.")
                } else {
                    if !entities.isEmpty {
                        print(NBPDiscoverFormatter.formatTable(entities: entities) {
                            $0.sanitizedForDisplay()
                        })
                    }
                    for server in slpServers {
                        print(Discover.formatSLPServer(server))
                    }
                    for server in bonjourServers {
                        print(Discover.formatBonjourServer(server))
                    }
                }
                try? FileHandle.standardOutput.synchronize()
            }
        }

        private func runWatch(
            io: any AppleTalkDatagramIO,
            interface: String,
            query: NBPDiscoverQuery,
            includeSLP: Bool,
            includeBonjour: Bool
        ) async throws {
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
            let renderState = WatchRenderState(
                scopeDesc: scopeDesc,
                includeSLP: includeSLP,
                includeBonjour: includeBonjour
            )
            var sources = ["AppleTalk"]
            if includeSLP { sources.append("SLP") }
            if includeBonjour { sources.append("Bonjour") }
            print("Watching for \(sources.joined(separator: " & ")) entities [\(scopeDesc)]... (Ctrl+C to stop)\n")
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

            let bonjourTask: Task<Void, Never>?
            if includeBonjour {
                let queryTimeout = timeoutDuration
                let nameFilter = name
                bonjourTask = Task {
                    while !Task.isCancelled {
                        let found = await AFPServerProber.discoverBonjour(
                            timeout: queryTimeout,
                            probeServers: true
                        )
                        let filtered = nameFilter == "="
                            ? found
                            : found.filter { server in
                                server.serviceName.localizedCaseInsensitiveContains(nameFilter)
                                    || (server.probe?.preferredDisplayName?.localizedCaseInsensitiveContains(nameFilter) ?? false)
                            }
                        await renderState.updateBonjour(filtered)
                        try? await Task.sleep(for: .seconds(5))
                    }
                }
            } else {
                bonjourTask = nil
            }
            defer { bonjourTask?.cancel() }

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
