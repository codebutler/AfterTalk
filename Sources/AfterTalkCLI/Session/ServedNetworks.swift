// ServedNetworks.swift
// AfterTalkCLI
//
// The networks that a server command runs on: all of this computer's, unless the user names one.

import AFPSession
import AppleTalkCore
import ArgumentParser
import Foundation
import Shared
import Utilities

/// Names to choose from, as in "'tcp', 'ethertalk', or 'aurp'".
func alternatives(_ names: [String]) -> String {
    let quoted = names.map { "'\($0)'" }
    return quoted.dropLast().joined(separator: ", ") + ", or " + (quoted.last ?? "")
}

extension GlobalOptions {
    /// The one network that the options name, or all networks of this computer if they name none.
    func networks(
        interface: String? = nil, transport: String? = nil, ltoudp: Bool = false, ltoudpGroup: String? = nil,
        aurp: String? = nil, aurpLocalPort: UInt16? = nil, serialDevice: String? = nil
    ) throws -> AppleTalkNetworks {
        let given = [interface, transport, ltoudpGroup, aurp, serialDevice, receiveInterface]
        guard ltoudp || given.contains(where: { AppleTalkLinkSettings.given($0) != nil }) else { return .all(mode: mode) }
        if let name = AppleTalkLinkSettings.given(transport),
           AppleTalkLinks.kind(typeName: name) == nil {
            throw ValidationError("Unknown AppleTalk transport '\(name)'. Use \(alternatives(AppleTalkLinks.typeNames)).")
        }
        do {
            return try .only(
                AppleTalkDatagramOpener.resolveTransport(
                    interface: interface, ltoudp: ltoudp, ltoudpGroup: ltoudpGroup, aurp: aurp,
                    aurpLocalPort: aurpLocalPort, serialDevice: serialDevice, transport: transport
                ),
                mode: mode, receiveInterface: receiveInterface
            )
        } catch {
            throw ValidationError(error.localizedDescription)
        }
    }

    /// The networks of these interfaces, or all networks of this computer without any. One that can't be used
    /// yet is tried again, which is no error.
    func networks(interfaces: [String]) throws -> AppleTalkNetworks {
        guard !interfaces.isEmpty else { return try networks() }
        let mode = mode
        let receiveInterface = interfaces.count == 1 ? receiveInterface : nil
        // A typing mistake is an error at once. Only opening is tried again.
        let transports = try Dictionary(interfaces.map { interface in
            do {
                return (interface, try AppleTalkDatagramOpener.resolveTransport(interface: interface))
            } catch {
                throw ValidationError(error.localizedDescription)
            }
        }, uniquingKeysWith: { first, _ in first })
        return AppleTalkNetworks(find: { interfaces }, make: { interface in
            guard let transport = transports[interface] else { throw AppleTalkIOError.deviceClosed }
            return try AppleTalkNetwork(transport: transport, mode: mode, receiveInterface: receiveInterface)
        })
    }

    func networks(_ link: AppleTalkLinkOptions, transport: String?) throws -> AppleTalkNetworks {
        try networks(
            interface: link.interface, transport: transport, ltoudp: link.ltoudp, ltoudpGroup: link.ltoudpGroup,
            aurp: link.aurp, aurpLocalPort: link.aurpLocalPort, serialDevice: link.serialDevice
        )
    }
}

/// Tells on which networks a server runs. They can change while it does.
enum ServedNetworks {
    static func printStarted(at address: AppleTalkAddress, interface: String, show: (String) -> Void = printAndFlush) {
        show("[network] On \(interface) at \(address.network).\(address.node)" + (address.socket == 0 ? "" : ".\(address.socket)"))
    }

    static func printStopped(interface: String, show: (String) -> Void = printAndFlush) {
        show("[network] No longer on \(interface)")
    }

    private static func printAndFlush(_ line: String) {
        printLine(line)
        fflush(nil)
    }

    /// Tells about networks on which the server could not start.
    static func printProblems(_ networks: [AppleTalkServedNetwork]) {
        for network in networks {
            if let problem = network.problem {
                warn("Not on \(network.interface): \(problem)")
            } else if let first = network.sameNetworkAs {
                warn("\(network.interface) leads to the same network as \(first).")
            }
        }
        if !networks.contains(where: { $0.address != nil }) {
            warn("No network can be used yet. The server starts on one as soon as it can.")
        }
    }

    /// Prints the networks of a server, and each change, until the task is cancelled.
    ///
    /// - Parameter show: Prints a line. A command that also reads typed text needs its own, because `fflush(nil)`
    ///   waits for the thread that reads.
    static func follow(
        _ networks: () async -> [AppleTalkServedNetwork], show: (String) -> Void = printAndFlush
    ) async {
        var shown: [String: AppleTalkAddress] = [:]
        var isFirst = true
        while !Task.isCancelled {
            let current = await networks()
            guard !Task.isCancelled else { return }
            var served: [String: AppleTalkAddress] = [:]
            for network in current where network.sameNetworkAs == nil { served[network.interface] = network.address }
            for (interface, _) in shown where served[interface] == nil { printStopped(interface: interface, show: show) }
            for (interface, address) in served.sorted(by: { $0.key < $1.key }) where shown[interface] != address {
                printStarted(at: address, interface: interface, show: show)
            }
            if isFirst { printProblems(current) }
            isFirst = false
            shown = served
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private static func warn(_ text: String) {
        try? FileHandle.standardError.write(contentsOf: Data((text.sanitizedForDisplay() + "\n").utf8))
    }
}
