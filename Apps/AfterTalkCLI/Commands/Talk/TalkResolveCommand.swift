// TalkResolveCommand.swift
// AfterTalkCLI
//
// AppleTalk NBP/AARP address resolution subcommand (`aft talk resolve`)

import ArgumentParser
import Dispatch
import Foundation
import AppleTalkCore
import AFPProtocol
import AFPSession
import Shared

extension TalkCommand {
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
}
