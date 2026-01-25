// TalkCommand.swift
// ClassicShareCLI
//
// AppleTalk network operations (discovery, address resolution)

import ArgumentParser
import Foundation
import AppleTalkCore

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

            // Track servers: key -> (displayName, lastSeen, markedUnavailable)
            var servers: [String: (display: String, lastSeen: Date, unavailable: Bool)] = [:]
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
                            let display = "\(tuple.object):\(tuple.type):\(tuple.zone) (\(addr))"
                            servers[key] = (display: display, lastSeen: Date(), unavailable: false)
                        }
                    }
                }

                // Update display periodically (every 0.5s)
                if Date().timeIntervalSince(lastRedraw) >= 0.5 {
                    let now = Date()
                    var needsRedraw = false

                    // Check for servers that became unavailable or should be removed
                    for (key, info) in servers {
                        let elapsed = now.timeIntervalSince(info.lastSeen)
                        if elapsed >= removeTimeout {
                            servers.removeValue(forKey: key)
                            needsRedraw = true
                        } else if elapsed >= unavailableTimeout && !info.unavailable {
                            servers[key] = (display: info.display, lastSeen: info.lastSeen, unavailable: true)
                            needsRedraw = true
                        }
                    }

                    // Redraw if needed
                    if needsRedraw || Date().timeIntervalSince(lastRedraw) >= 1.0 {
                        redrawServerList(servers)
                        lastRedraw = now
                    }
                }
            }
        }

        private func redrawServerList(_ servers: [String: (display: String, lastSeen: Date, unavailable: Bool)]) {
            // Move cursor up and clear (we'll track how many lines we printed)
            // For simplicity, clear screen and redraw from top
            print("\u{1B}[2J\u{1B}[H", terminator: "") // Clear screen, move to home
            print("Watching for AppleTalk servers... (Ctrl+C to stop)\n")

            let sorted = servers.sorted { $0.value.display < $1.value.display }
            for (_, info) in sorted {
                if info.unavailable {
                    print("\(info.display) (unavailable)")
                } else {
                    print(info.display)
                }
            }
            fflush(stdout)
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
