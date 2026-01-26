// DiscoveredServer.swift
// ClassicShare
//
// Model for servers discovered via AppleTalk NBP

import Foundation

/// A server discovered via AppleTalk NBP (Name Binding Protocol)
struct DiscoveredServer: Identifiable, Hashable {
    let id: String  // Unique key: "object:type:zone@net.node.socket"

    /// NBP name components
    let object: String      // Server name (e.g., "Mac7")
    let type: String        // Service type (e.g., "AFPServer")
    let zone: String        // AppleTalk zone (e.g., "*")

    /// AppleTalk address
    let network: UInt16
    let node: UInt8
    let socket: UInt8

    /// TCP/IP addresses (if server advertises them via GetStatus)
    var tcpAddresses: [String]

    /// Tracking for availability
    var lastSeen: Date
    var isUnavailable: Bool

    /// AppleTalk address string (e.g., "65280.226.254")
    var addressString: String {
        "\(network).\(node).\(socket)"
    }

    /// Display name for the UI
    var displayName: String {
        object
    }

    /// Full NBP name (object:type:zone)
    var nbpName: String {
        "\(object):\(type):\(zone)"
    }

    /// Best connection address - prefer TCP if available
    var preferredAddress: String? {
        tcpAddresses.first
    }

    /// Whether this server has a TCP/IP address for direct connection
    var hasTCPAddress: Bool {
        !tcpAddresses.isEmpty
    }

    init(
        object: String,
        type: String,
        zone: String,
        network: UInt16,
        node: UInt8,
        socket: UInt8,
        tcpAddresses: [String] = [],
        lastSeen: Date = Date(),
        isUnavailable: Bool = false
    ) {
        self.id = "\(object):\(type):\(zone)@\(network).\(node).\(socket)"
        self.object = object
        self.type = type
        self.zone = zone
        self.network = network
        self.node = node
        self.socket = socket
        self.tcpAddresses = tcpAddresses
        self.lastSeen = lastSeen
        self.isUnavailable = isUnavailable
    }
}
