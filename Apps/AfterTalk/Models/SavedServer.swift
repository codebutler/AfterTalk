// SavedServer.swift
// AfterTalk
//
// Model for saved server connections (passwords stored exclusively in Keychain, never in UserDefaults)

import Foundation

/// A saved AFP server connection
struct SavedServer: Identifiable, Codable, Hashable {
    let id: UUID

    /// Server hostname/IP address (TCP) or AppleTalk net.node.socket (EtherTalk)
    var host: String

    /// Server port (default 548, unused for AppleTalk)
    var port: UInt16

    /// Username (empty for guest)
    var username: String

    /// Optional Ethernet interface for AppleTalk (nil means TCP)
    var appleTalkInterface: String?

    /// Display name for UI
    var displayName: String

    /// Last successful connection time
    var lastConnected: Date?

    /// Favorite flag
    var isFavorite: Bool

    /// Keychain server identifier matching AfterTalkFS lookup format
    var keychainServerKey: String {
        if appleTalkInterface != nil {
            return host
        }
        return "\(host):\(port)"
    }

    init(
        host: String,
        port: UInt16 = 548,
        username: String = "",
        appleTalkInterface: String? = nil,
        displayName: String? = nil,
        isFavorite: Bool = false
    ) {
        self.id = UUID()
        self.host = host
        self.port = port
        self.username = username
        self.appleTalkInterface = appleTalkInterface
        self.displayName = displayName ?? host
        self.isFavorite = isFavorite
    }

    private enum CodingKeys: String, CodingKey {
        case id, host, port, username, appleTalkInterface, displayName, lastConnected, isFavorite
    }

    /// Whether this is a guest connection
    var isGuestLogin: Bool {
        username.isEmpty || username.lowercased() == "guest"
    }

    /// Whether this server uses AppleTalk (EtherTalk) instead of TCP
    var isAppleTalk: Bool {
        appleTalkInterface != nil
    }

    /// AFP URL for display/reference (never contains plaintext password)
    var afpURL: URL? {
        var components = URLComponents()
        components.scheme = isAppleTalk ? "aft+at" : "afp"
        if let iface = appleTalkInterface {
            components.host = iface
            components.path = "/\(host)"
        } else {
            components.host = host
            components.port = port == 548 ? nil : Int(port)
        }
        if !isGuestLogin {
            components.user = username
        }
        return components.url
    }

    /// Display string for the server
    var displayString: String {
        if !displayName.isEmpty && displayName != host {
            return displayName
        }
        if !isAppleTalk && port != 548 {
            return "\(host):\(port)"
        }
        return host
    }
}
