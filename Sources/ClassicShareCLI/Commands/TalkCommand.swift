// TalkCommand.swift
// ClassicShareCLI
//
// AppleTalk network operations (discovery, address resolution)

import ArgumentParser
import Foundation
import AppleTalkCore
import AFPProtocol

// MARK: - Talk Command (AppleTalk operations)

struct TalkCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "talk",
        abstract: "AppleTalk network operations",
        subcommands: [Discover.self, Resolve.self]
    )

    @OptionGroup var root: CSAFPCommand

    @Option(name: [.short, .long], help: "Ethernet interface (default: system default route)")
    var interface: String?

    /// Resolve the interface to use, preferring explicit option, then default route.
    func resolveInterface() -> String {
        if let explicit = interface {
            return explicit
        }
        return PlatformFactory.defaultEthernetInterface() ?? "en0"
    }

    // MARK: - Discover Subcommand

    struct Discover: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "discover",
            abstract: "Discover AppleTalk servers via NBP"
        )

        @OptionGroup var parent: TalkCommand

        @Option(name: .long, help: "NBP zone for server discovery (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "NBP object name filter (default: '=')")
        var name: String = "="

        @Flag(name: .long, help: "Continuously watch for servers appearing/disappearing")
        var watch: Bool = false

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let iface = parent.resolveInterface()

            if watch {
                try await runWatch(interface: iface)
            } else {
                let servers = try await AppleTalkDiscovery.listServers(
                    interface: iface,
                    objectName: name == "=" ? nil : name,
                    zone: zone == "*" ? nil : zone,
                    mode: .local,
                    receiveInterface: nil,
                    localNode: nil
                )

                if servers.isEmpty {
                    print("No AppleTalk servers found.")
                } else {
                    for server in servers {
                        print(server.displayName)
                    }
                }
            }
        }

        private func runWatch(interface: String) async throws {
            let io = LocalAppleTalkService()
            try await io.open(interface: interface, promiscuous: true)
            defer { Task { await io.close() } }

            let localAddress = try await AppleTalkAddressAcquirer.acquire(interface: interface, io: io)
            try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)

            let nbpRequest = NBPBuilder.lookupPacket(
                object: name == "=" ? "=" : name,
                type: "AFPServer",
                zone: zone == "*" ? "*" : zone,
                id: UInt8.random(in: 1...255),
                address: AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)
            )

            // Use actor for thread-safe server tracking
            let serverTracker = WatchServerTracker()
            var lastLookup = Date.distantPast
            var lastRedraw = Date.distantPast
            let unavailableTimeout: TimeInterval = 10.0
            let removeTimeout: TimeInterval = 30.0

            print("Watching for AppleTalk servers... (Ctrl+C to stop)\n")

            while true {
                // Send NBP lookup every 2 seconds
                if Date().timeIntervalSince(lastLookup) >= 2.0 {
                    try await io.sendDDP(
                        destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                        sourceSocket: 0x20,
                        protocolType: DDPConstants.protocolNBP,
                        payload: nbpRequest
                    )
                    try await io.sendDDP(
                        destination: AppleTalkAddress(network: localAddress.network, node: 0xFF, socket: NBPConstants.nisSocket),
                        sourceSocket: 0x20,
                        protocolType: DDPConstants.protocolNBP,
                        payload: nbpRequest
                    )
                    lastLookup = Date()
                }

                // Read incoming packets (non-blocking due to BPF timeout)
                if let datagram = try await io.readDDP() {
                    if datagram.protocolType == DDPConstants.protocolNBP {
                        let tuples = NBPParser.parseLookupReply(datagram.payload)
                        for tuple in tuples {
                            let key = "\(tuple.object):\(tuple.type):\(tuple.zone)@\(tuple.network).\(tuple.node).\(tuple.socket)"
                            let addr = "\(tuple.network).\(tuple.node).\(tuple.socket)"
                            let nbpName = "\(tuple.object):\(tuple.type):\(tuple.zone)"
                            let serverAddr = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)

                            let isNew = await serverTracker.updateServer(
                                key: key,
                                nbpName: nbpName,
                                atalkAddress: addr
                            )

                            // Query GetStatus for new servers
                            if isNew {
                                Task {
                                    let tcpAddresses = await self.fetchTCPAddresses(
                                        serverAddress: serverAddr,
                                        localNode: localAddress.node,
                                        interface: interface
                                    )
                                    await serverTracker.setTCPAddresses(key: key, addresses: tcpAddresses)
                                }
                            }
                        }
                    }
                }

                // Update display periodically (every 0.5s)
                if Date().timeIntervalSince(lastRedraw) >= 0.5 {
                    await serverTracker.expireServers(
                        unavailableTimeout: unavailableTimeout,
                        removeTimeout: removeTimeout
                    )

                    // Redraw periodically
                    if Date().timeIntervalSince(lastRedraw) >= 1.0 {
                        let servers = await serverTracker.allServers()
                        redrawServerList(servers)
                        lastRedraw = Date()
                    }
                }
            }
        }

        /// Fetch TCP addresses from a server via AFP GetStatus
        private func fetchTCPAddresses(
            serverAddress: AppleTalkAddress,
            localNode: UInt8,
            interface: String
        ) async -> [String] {
            do {
                // Create a separate I/O channel for GetStatus
                let statusIO = LocalAppleTalkService()
                try await statusIO.open(interface: interface, promiscuous: true)
                defer { Task { await statusIO.close() } }

                try await statusIO.setLocalAddress(network: serverAddress.network, node: localNode)

                // Create dispatcher and ASP client
                let sourceSocket: UInt8 = 0x21  // Different socket than NBP
                let dispatcher = AppleTalkPacketDispatcher(io: statusIO, sourceSocket: sourceSocket)
                await dispatcher.setLocalNode(localNode)
                await dispatcher.setServerNode(serverAddress.node)
                await dispatcher.start()
                defer { Task { await dispatcher.stop() } }

                let aspClient = ASPClient(dispatcher: dispatcher, serverSLS: serverAddress, sourceSocket: sourceSocket)
                let statusData = try await aspClient.getStatus()

                // Parse server info to extract TCP addresses
                let info = try AFPServerInfo(data: statusData)
                return info.networkAddresses.compactMap { addr -> String? in
                    switch addr {
                    case .ip(let ip, let port):
                        if let port, port != 548 {
                            return "\(ip):\(port)"
                        }
                        return ip
                    case .dns(let name):
                        return name
                    case .ipv6, .unknown:
                        return nil
                    }
                }
            } catch {
                return []
            }
        }

        private func redrawServerList(_ servers: [String: WatchServerInfo]) {
            // Clear screen and redraw from top
            print("\u{1B}[2J\u{1B}[H", terminator: "")
            print("Watching for AppleTalk servers... (Ctrl+C to stop)\n")

            let sorted = servers.sorted { $0.value.nbpName < $1.value.nbpName }
            for (_, info) in sorted {
                var line = "\(info.nbpName) (\(info.atalkAddress))"
                if !info.tcpAddresses.isEmpty {
                    line += " " + info.tcpAddresses.joined(separator: " ")
                }
                if info.unavailable {
                    line += " (unavailable)"
                }
                print(line)
            }
            fflush(stdout)
        }
    }

    /// Server info for watch mode
    struct WatchServerInfo: Sendable {
        let nbpName: String
        let atalkAddress: String
        var tcpAddresses: [String]
        var lastSeen: Date
        var unavailable: Bool
    }

    /// Actor to track servers in watch mode (thread-safe)
    actor WatchServerTracker {
        private var servers: [String: WatchServerInfo] = [:]
        private var pendingQueries: Set<String> = []

        /// Update a server's info, returns true if this is a new server
        func updateServer(key: String, nbpName: String, atalkAddress: String) -> Bool {
            let isNew = servers[key] == nil && !pendingQueries.contains(key)
            if isNew {
                pendingQueries.insert(key)
            }
            servers[key] = WatchServerInfo(
                nbpName: nbpName,
                atalkAddress: atalkAddress,
                tcpAddresses: servers[key]?.tcpAddresses ?? [],
                lastSeen: Date(),
                unavailable: false
            )
            return isNew
        }

        /// Set TCP addresses for a server
        func setTCPAddresses(key: String, addresses: [String]) {
            pendingQueries.remove(key)
            if var server = servers[key] {
                server.tcpAddresses = addresses
                servers[key] = server
            }
        }

        /// Expire old servers
        func expireServers(unavailableTimeout: TimeInterval, removeTimeout: TimeInterval) {
            let now = Date()
            for (key, info) in servers {
                let elapsed = now.timeIntervalSince(info.lastSeen)
                if elapsed >= removeTimeout {
                    servers.removeValue(forKey: key)
                    pendingQueries.remove(key)
                } else if elapsed >= unavailableTimeout && !info.unavailable {
                    var updated = info
                    updated.unavailable = true
                    servers[key] = updated
                }
            }
        }

        /// Get all servers sorted by name
        func allServers() -> [String: WatchServerInfo] {
            servers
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

            let iface = parent.resolveInterface()

            let io = LocalAppleTalkService()
            try await io.open(interface: iface, promiscuous: true)
            defer { Task { await io.close() } }

            // Determine if this is an NBP name or AppleTalk address
            let parsedAddress: AppleTalkAddress
            let displayAddress: String

            // Try to parse as AppleTalk address first (net.node or net.node.socket)
            if let address = try? AppleTalkAddressParser.parse(target) {
                parsedAddress = address
                displayAddress = target
                try await io.setLocalAddress(network: parsedAddress.network, node: localNode)
            } else {
                // Treat as NBP name (object, object:type, or object:type:zone)
                let (object, type, zone) = parseNBPName(target)
                let nbpName = "\(object):\(type):\(zone)"

                // Show the full NBP name if it differs from input
                if target != nbpName {
                    print("\(target) -> \(nbpName)")
                }

                // Acquire local address for NBP lookup
                var localAddress = try await AppleTalkAddressAcquirer.acquire(interface: iface, io: io)
                if localNode != 1 {
                    localAddress = AppleTalkAddress(network: localAddress.network, node: localNode, socket: 0)
                }
                try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)

                // Do NBP lookup
                let nbpRequest = NBPBuilder.lookupPacket(
                    object: object,
                    type: type,
                    zone: zone,
                    id: UInt8.random(in: 1...255),
                    address: AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)
                )

                guard let tuple = try await nbpLookupFirst(io: io, localAddress: localAddress, nbpRequest: nbpRequest) else {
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

        /// Parse NBP name in format "object:type:zone" or "object:type" (zone defaults to "*")
        private func parseNBPName(_ name: String) -> (object: String, type: String, zone: String) {
            let parts = name.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            let object = parts.count > 0 ? String(parts[0]) : "="
            let type = parts.count > 1 ? String(parts[1]) : "AFPServer"
            let zone = parts.count > 2 ? String(parts[2]) : "*"
            return (object, type, zone)
        }

        /// Do NBP lookup and return the first matching tuple
        private func nbpLookupFirst(
            io: AppleTalkDatagramIO,
            localAddress: AppleTalkAddress,
            nbpRequest: Data
        ) async throws -> NBPTuple? {
            let deadline = Date().addingTimeInterval(3.0)
            var lastLookup = Date.distantPast

            while Date() < deadline {
                if Date().timeIntervalSince(lastLookup) >= 1.0 {
                    // Send to both local net broadcast and net 0 broadcast
                    try await io.sendDDP(
                        destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                        sourceSocket: 0x20,
                        protocolType: DDPConstants.protocolNBP,
                        payload: nbpRequest
                    )
                    try await io.sendDDP(
                        destination: AppleTalkAddress(network: localAddress.network, node: 0xFF, socket: NBPConstants.nisSocket),
                        sourceSocket: 0x20,
                        protocolType: DDPConstants.protocolNBP,
                        payload: nbpRequest
                    )
                    lastLookup = Date()
                }

                if let datagram = try await io.readDDP() {
                    guard datagram.protocolType == DDPConstants.protocolNBP else { continue }
                    let tuples = NBPParser.parseLookupReply(datagram.payload)
                    if let first = tuples.first {
                        return first
                    }
                }
            }
            return nil
        }
    }
}
