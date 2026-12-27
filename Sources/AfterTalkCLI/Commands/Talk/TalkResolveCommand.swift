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

        @Option(name: .long, help: "Local AppleTalk node ID (default: auto-acquire via AARP)")
        var localNode: UInt8?

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            if let localNode, localNode == 0 || localNode == 0xFF {
                throw ValidationError("--local-node must be between 1 and 254.")
            }

            let transport = parent.resolveTransport()
            if case .etherTalk = transport {
                // Fall through to EtherTalk AARP + NBP resolution below
            } else {
                let opened = try await AppleTalkDatagramOpener.open(
                    transport: transport,
                    mode: parent.root.globalOptions.mode,
                    replySocket: 0x20,
                    preferredNode: localNode,
                    promiscuous: true
                )
                let label: String
                switch transport {
                case .ltoUDP: label = "LToUDP"
                case .aurp(let h, let p, _): label = "AURP \(h):\(p)"
                case .tashTalk(let dev): label = "TashTalk \(dev)"
                default: label = opened.interface
                }
                do {
                    try await runResolveNBPOnly(io: opened.io, spec: opened.interface, label: label)
                    await opened.io.close()
                } catch {
                    await opened.io.close()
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

        /// Parses either a 3-part `net.node.socket` or 2-part `net.node` AppleTalk address.
        private static func parseDirectAddress(_ raw: String) -> AppleTalkAddress? {
            if let full = try? AddressParser.parseAddress(raw) {
                return full
            }
            if let pair = try? AddressParser.parseAddressWithoutSocket(raw) {
                return AppleTalkAddress(network: pair.network, node: pair.node, socket: 0)
            }
            return nil
        }

        private func runResolveNBPOnly(io: any AppleTalkDatagramIO, spec: String, label: String) async throws {
            if let address = Self.parseDirectAddress(target) {
                print("\(address.network).\(address.node).\(address.socket) (\(label); no AARP MAC)")
                return
            }
            let parsed = NBPNameParser.parse(target)
            let (object, type, zone) = (parsed.object, parsed.type, parsed.zone)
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
            if let address = Self.parseDirectAddress(target) {
                parsedAddress = address
                displayAddress = target
                if let explicitNode = localNode {
                    try await io.setLocalAddress(network: parsedAddress.network, node: explicitNode)
                } else {
                    // Acquire a collision-free local address via ZIP GetNetInfo + AARP probing
                    // (Inside AppleTalk, 2nd Ed., Ch. 2 pp. 2-12–2-16) so we never collide with
                    // a peer holding 65280.1 (a common startup-range address on Classic Mac OS).
                    _ = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                        interface: iface,
                        io: io,
                        replySocket: 0x20,
                        fetchZoneList: false,
                        probeTimeout: .milliseconds(300)
                    )
                }
            } else {
                // Treat as NBP name (object, object:type, object:type:zone, or object:type@zone)
                let parsed = NBPNameParser.parse(target)
                let (object, type, zone) = (parsed.object, parsed.type, parsed.zone)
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
                if let explicitNode = localNode {
                    localAddress = AppleTalkAddress(network: localAddress.network, node: explicitNode, socket: 0)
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
    }
}
