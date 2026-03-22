// DiscoveredServer.swift
// AfterTalkGUI
//
// Model for servers discovered via AppleTalk NBP
// (Adapted from Apps/AfterTalk/Models/DiscoveredServer.swift)

import Foundation

/// A server discovered via AppleTalk NBP (Name Binding Protocol)
struct DiscoveredServer: Identifiable, Equatable {
    let id: String

    /// NBP name components
    let object: String      // Server name (e.g., "Mac7")
    let type: String        // Service type (e.g., "AFPServer")
    let zone: String        // AppleTalk zone (e.g., "*")

    /// AppleTalk address
    let network: UInt16
    let node: UInt8
    let socket: UInt8

    /// Tracking
    var lastSeen: Date
    var isUnavailable: Bool

    /// Display name for the UI
    var displayName: String { object }

    /// AppleTalk address string
    var addressString: String { "\(network).\(node).\(socket)" }

    init(
        object: String,
        type: String,
        zone: String,
        network: UInt16,
        node: UInt8,
        socket: UInt8,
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
        self.lastSeen = lastSeen
        self.isUnavailable = isUnavailable
    }
}
