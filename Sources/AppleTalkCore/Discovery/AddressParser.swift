// AddressParser.swift
// AppleTalkCore
//
// Parsing utilities for AppleTalk addresses and NBP tuples.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Parses AppleTalk addresses and NBP tuples
public enum AddressParser {
    /// Parse an AppleTalk address from string format
    /// Accepts: "net.node.socket" or "net:node:socket"
    /// Example: "65280.1.250" or "65280:1:250"
    public static func parseAddress(_ text: String) throws -> AppleTalkAddress {
        let parts = text.split(whereSeparator: { $0 == "." || $0 == ":" }).map(String.init)

        guard parts.count == 3,
              let net = UInt16(parts[0]),
              let nodeValue = UInt16(parts[1]),
              let socketValue = UInt16(parts[2]),
              nodeValue <= UInt8.max,
              socketValue <= UInt8.max else {
            throw DiscoveryError.notAvailable(
                "Invalid AppleTalk address. Use net.node.socket (e.g., 65280.1.250)"
            )
        }

        return AppleTalkAddress(
            network: net,
            node: UInt8(nodeValue),
            socket: UInt8(socketValue)
        )
    }

    /// Parse an AppleTalk address without socket (uses default socket 0)
    /// Accepts: "net.node" or "net:node"
    public static func parseAddressWithoutSocket(_ text: String) throws -> (network: UInt16, node: UInt8) {
        let parts = text.split(whereSeparator: { $0 == "." || $0 == ":" }).map(String.init)

        guard parts.count >= 2,
              let net = UInt16(parts[0]),
              let nodeValue = UInt16(parts[1]),
              nodeValue <= UInt8.max else {
            throw DiscoveryError.notAvailable(
                "Invalid AppleTalk address. Use net.node (e.g., 65280.1)"
            )
        }

        return (network: net, node: UInt8(nodeValue))
    }

    /// Parse "net.node.socket", or "net.node" with socket 0. Nil for anything else, such as a name.
    public static func parseNodeOrSocketAddress(_ text: String) -> AppleTalkAddress? {
        // An empty field makes it a name: "123::42" is the server "123" of the default type in zone "42".
        let fields = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "." || $0 == ":" })
        guard !fields.contains(where: \.isEmpty) else { return nil }
        if let full = try? parseAddress(text) { return full }
        guard fields.count == 2,
              let pair = try? parseAddressWithoutSocket(text) else { return nil }
        return AppleTalkAddress(network: pair.network, node: pair.node, socket: 0)
    }
}

// MARK: - AppleTalkAddress Extensions

extension AppleTalkAddress: CustomStringConvertible {
    public var description: String {
        "\(network).\(node).\(socket)"
    }
}

extension AppleTalkAddress {
    /// Format as "network.node" (without socket)
    public var shortDescription: String {
        "\(network).\(node)"
    }
}
