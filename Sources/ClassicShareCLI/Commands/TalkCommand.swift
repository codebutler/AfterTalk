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

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let iface = parent.resolveInterface()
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

    // MARK: - Resolve Subcommand

    struct Resolve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "resolve",
            abstract: "Resolve AppleTalk address to MAC via AARP"
        )

        @OptionGroup var parent: TalkCommand

        @Argument(help: "AppleTalk address (e.g., 65280.128.250)")
        var address: String

        @Option(name: .long, help: "Local AppleTalk node ID (default: 1)")
        var localNode: UInt8 = 1

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let iface = parent.resolveInterface()
            let parsedAddress = try AppleTalkAddressParser.parse(address)

            let io = LocalAppleTalkService()
            try await io.open(interface: iface, promiscuous: false)
            defer { Task { await io.close() } }

            // Set local address (use same network as target)
            try await io.setLocalAddress(network: parsedAddress.network, node: localNode)

            // Try to resolve with 2 second timeout
            if let mac = try await io.resolveMACAddress(for: parsedAddress, timeoutSeconds: 2.0) {
                print("\(address) -> \(mac)")
            } else {
                print("\(address) -> (timeout)")
            }
        }
    }
}
