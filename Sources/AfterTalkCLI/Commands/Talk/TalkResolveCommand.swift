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
import Utilities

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

            let transport = try parent.resolveTransport()
            if case .etherTalk(let interface) = transport {
                // Only the raw Ethernet connection can ask for a MAC address, so this never uses the helper.
                try await runResolve(interface: interface)
            } else {
                try await runResolveNBPOnly(transport: transport)
            }
        }

        private func runResolveNBPOnly(transport: NetworkTransport) async throws {
            if let address = AddressParser.parseNodeOrSocketAddress(target) {
                let label = switch transport {
                case .ltoUDP: "LToUDP"
                case .aurp(let host, let port, _): "AURP \(host):\(port)"
                case .tashTalk(let device): "TashTalk \(device)"
                default: transport.appleTalkInterface ?? ""
                }
                print("\(address.network).\(address.node).\(address.socket) (\(label); no AARP MAC)")
                return
            }
            let query = parsedTarget()
            let tuples = try await withAppleTalkClient(
                transport: transport,
                mode: parent.root.globalOptions.mode,
                replySocket: 0x20,
                preferredNode: localNode
            ) { client in
                try await client.lookUp(object: query.object, type: query.type, zone: query.zone)
            }
            guard let tuple = tuples.first else {
                print("\(query.name) -> (not found)")
                throw ExitCode.failure
            }
            print("\(query.name) -> \(tuple.network).\(tuple.node).\(tuple.socket)")
        }

        /// The NBP name to look for. Prints it when it differs from what was typed.
        private func parsedTarget() -> (name: String, object: String, type: String, zone: String) {
            let parsed = NBPNameParser.parse(target)
            let name = "\(parsed.object):\(parsed.type)@\(parsed.zone)"
            if target != name {
                print("\(target) -> \(name)")
            }
            return (name, parsed.object, parsed.type, parsed.zone)
        }

        private func runResolve(interface: String) async throws {
            let io = LocalAppleTalkService()
            let address = AddressParser.parseNodeOrSocketAddress(target)

            if let address, let localNode {
                try await withCleanup({ await io.close() }) {
                    try await io.open(interface: interface, promiscuous: true)
                    try await io.setLocalAddress(network: address.network, node: localNode)
                    try await requireMACAddress(of: address, io: io)
                }
                return
            }

            let query = address == nil ? parsedTarget() : nil
            // Finds a free address with AARP, so that we never collide with a peer holding 65280.1, a common
            // startup-range address on Classic Mac OS (Inside AppleTalk, 2nd Ed., Ch. 2 pp. 2-12 to 2-16).
            try await withAppleTalkClient(
                io,
                interface: interface,
                replySocket: 0x20,
                setup: AppleTalkClientSetup(node: localNode)
            ) { client in
                if let address {
                    try await requireMACAddress(of: address, io: io)
                } else if let query {
                    let tuples = try await client.lookUp(object: query.object, type: query.type, zone: query.zone)
                    guard let tuple = tuples.first else {
                        print("\(query.name) -> (not found)")
                        throw ExitCode.failure
                    }
                    let found = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                    let shown = "\(found.network).\(found.node).\(found.socket)"
                    print("\(query.name) -> \(shown)")
                    // The name was found, also when its Mac is behind a router and has no MAC address here.
                    _ = try await printMACAddress(of: found, shownAs: shown, io: io)
                }
            }
        }

        /// Prints the MAC address of the address that was asked for. Without one, nothing was found.
        private func requireMACAddress(of address: AppleTalkAddress, io: LocalAppleTalkService) async throws {
            guard try await printMACAddress(of: address, shownAs: target, io: io) else { throw ExitCode.failure }
        }

        private func printMACAddress(
            of address: AppleTalkAddress, shownAs shown: String, io: LocalAppleTalkService
        ) async throws -> Bool {
            if let mac = try await io.resolveMACAddress(for: address, timeoutSeconds: 2.0) {
                print("\(shown) -> \(mac)")
                return true
            }
            print("\(shown) -> (timeout)")
            return false
        }
    }
}
