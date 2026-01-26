// SavedServer.swift
// ClassicShare
//
// Model for saved server connections

import Foundation

/// A saved AFP server connection
struct SavedServer: Identifiable, Codable, Hashable {
    let id: UUID

    /// Server hostname or IP address
    var host: String

    /// Server port (default 548)
    var port: UInt16

    /// Username (empty for guest)
    var username: String

    /// Password (TODO: move to Keychain)
    var password: String

    /// Display name for UI
    var displayName: String

    /// Last successful connection time
    var lastConnected: Date?

    /// Favorite flag
    var isFavorite: Bool

    init(host: String,
         port: UInt16 = 548,
         username: String = "",
         password: String = "",
         displayName: String? = nil,
         isFavorite: Bool = false) {
        self.id = UUID()
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.displayName = displayName ?? host
        self.isFavorite = isFavorite
    }

    /// Whether this is a guest connection
    var isGuestLogin: Bool {
        return username.isEmpty || username.lowercased() == "guest"
    }

    /// AFP URL for this server
    var afpURL: URL? {
        var components = URLComponents()
        components.scheme = "afp"
        components.host = host
        components.port = port == 548 ? nil : Int(port)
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
        if port != 548 {
            return "\(host):\(port)"
        }
        return host
    }
}
