// TalkCommand.swift
// AfterTalkCLI
//
// AppleTalk network operations (discovery, address resolution)

import ArgumentParser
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
        subcommands: [Discover.self, Zones.self, Resolve.self, Sniff.self]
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

    @Option(name: .long, help: "Transport: ethertalk, ltoudp, or aurp")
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

            let transport = parent.resolveTransport()

            let factory = try parent.root.globalOptions.makeServiceFactory()

            if watch {
                try await runWatch(transport: transport, factory: factory)
            } else {
                let servers = try await factory.discoverServers(
                    transport: transport,
                    objectName: name == "=" ? nil : name,
                    zone: zone == "*" ? nil : zone,
                    timeout: 3.0
                )

                if servers.isEmpty {
                    print("No AppleTalk servers found.")
                } else {
                    for server in servers {
                        print(server.displayName.sanitizedForDisplay())
                    }
                }
            }
        }

        private func runWatch(transport: NetworkTransport, factory: ServiceFactory) async throws {
            let stream = factory.watchServers(transport: transport)

            print("Watching for AppleTalk servers... (Ctrl+C to stop)\n")

            for try await servers in stream {
                // Clear screen and redraw from top
                print("\u{1B}[2J\u{1B}[H", terminator: "")
                print("Watching for AppleTalk servers... (Ctrl+C to stop)\n")

                let sorted = servers.sorted { $0.displayName < $1.displayName }
                for server in sorted {
                    print(server.displayName.sanitizedForDisplay())
                }
                // Flush output buffer to ensure display updates immediately
                try? FileHandle.standardOutput.synchronize()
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
