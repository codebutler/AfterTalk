// SavedServer.swift
// AfterTalkClient
//
// A server connection saved by the desktop app.
//
// Passwords are in ``SavedPasswordStore``, not in servers.json. `password` and `volumePassword`
// exist only in memory and are deliberately absent from the encoded JSON.

public import AppleTalkCore
public import Foundation

/// Another server has the address of a saved one.
public struct SavedServerReplaced: LocalizedError {
    public let savedName: String
    public let name: String

    public init(savedName: String, name: String) {
        self.savedName = savedName
        self.name = name
    }

    public var errorDescription: String? {
        "\u{201C}\(name)\u{201D} now has the address of \u{201C}\(savedName)\u{201D}. Choose the server from the list in the Chooser."
    }
}

/// A saved server connection with credentials
public struct SavedServer: Codable, Identifiable, Equatable, Sendable {
    public var id: String { key }

    public let name: String              // Display name (server name or host)
    public let transportType: String     // See NetworkTransport.typeName
    public let host: String              // TCP host or AppleTalk address string
    public let port: UInt16              // TCP port
    public let interface: String?        // AppleTalkLink.interface
    /// The AppleTalk zone it was found in, or `nil` when that is not known.
    public var zone: String?

    public var isGuest: Bool
    public var username: String
    public var password: String = ""     // From SavedPasswordStore; never encoded to disk
    public var lastVolume: String        // Last opened volume name
    public var volumePassword: String = "" // From SavedPasswordStore; never encoded to disk
    public var lastConnected: Date

    /// Tells saved servers apart, and starts the names that their passwords are stored under.
    public var key: String {
        Self.key(transportType: transportType, host: host, port: port, interface: interface, zone: zone, name: name)
    }

    /// The key of a saved server, for the desktop app and for `aft`.
    ///
    /// An AppleTalk server is known by its network, zone and name, since its address can be another one after
    /// each start. The 0 is where other servers have a port; passwords are already stored under such keys.
    public static func key(
        transportType: String, host: String, port: UInt16, interface: String?, zone: String?, name: String
    ) -> String {
        guard AppleTalkLinks.kind(typeName: transportType) != nil else { return "\(transportType)://\(host):\(port)" }
        let network = link(transportType: transportType, interface: interface)?.networkID ?? interface ?? ""
        let place = zone.map { "\($0.lowercased()):" } ?? ""
        return "\(transportType)://\(network):0/\(place)\(name.lowercased())"
    }

    /// The AppleTalk network that a saved server is on. `nil` for TCP, and when it isn't known.
    public static func link(transportType: String, interface: String?) -> (any AppleTalkLink)? {
        guard let interface, !interface.isEmpty, AppleTalkLinks.kind(typeName: transportType) != nil else { return nil }
        return try? AppleTalkLinks.link(
            options: AppleTalkLinkSettings(interface: interface, transport: transportType)
        )
    }

    /// Human-readable connection description
    /// How the entry reads in a list: the server's name, then how to reach it,
    /// and the volume last opened.
    ///
    /// A TCP server saved before it has announced a name has its host *as* its
    /// name, and showing both spelled the address twice.
    public var listLabel: String {
        let reach = connectionDescription
        let head = name == reach ? name : "\(name)  (\(reach))"
        return lastVolume.isEmpty ? head : "\(head)  [\(lastVolume)]"
    }

    public var connectionDescription: String {
        switch transportType {
        case "tcp":
            return port == 548 ? host : "\(host):\(port)"
        case "ethertalk":
            return "AT \(host)"
        default:
            return host
        }
    }

    public init(
        name: String,
        transportType: String,
        host: String,
        port: UInt16,
        interface: String?,
        zone: String? = nil,
        isGuest: Bool,
        username: String,
        password: String,
        lastVolume: String,
        volumePassword: String,
        lastConnected: Date
    ) {
        self.name = name
        self.transportType = transportType
        self.host = host
        self.port = port
        self.interface = interface
        self.zone = zone
        self.isGuest = isGuest
        self.username = username
        self.password = password
        self.lastVolume = lastVolume
        self.volumePassword = volumePassword
        self.lastConnected = lastConnected
    }

    private enum CodingKeys: String, CodingKey {
        case name, transportType, host, port, interface, zone
        case isGuest, username, lastVolume, lastConnected
        // `password` and `volumePassword` are left out on purpose: they are never written here.
    }
}

extension SavedServer {
    /// Refuses a server that has another name than this one. Call it before sending the login: AppleTalk node
    /// numbers are given out again, so another Mac can have the saved address by now.
    ///
    /// - Parameter announced: The name that the server at the saved address gives.
    public func requireName(_ announced: String) throws {
        guard AppleTalkLinks.kind(typeName: transportType) != nil else { return }
        if announced.caseInsensitiveCompare(name) != .orderedSame {
            throw SavedServerReplaced(savedName: name, name: announced)
        }
    }

    /// The list of saved servers that the desktop app keeps.
    public static var appListURL: URL {
        SavedPasswordStore.applicationSupportDirectory().appendingPathComponent("servers.json")
    }

    /// Reads a list of saved servers. Records that cannot be read are skipped.
    ///
    /// - Parameter passwords: Where to look up the password of each record's own user and its volume
    ///   password. With `nil`, the passwords stay empty.
    public static func loadList(from url: URL, passwords: SavedPasswordStore?) -> [SavedServer] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var servers = LossyJSONArray.decode(SavedServer.self, from: data, using: decoder).elements
        guard let passwords else { return servers }
        for index in servers.indices {
            let server = servers[index]
            if !server.isGuest {
                servers[index].password = passwords.loginPassword(serverKey: server.key, username: server.username) ?? ""
            }
            servers[index].volumePassword = passwords.load(.volume, account: server.key) ?? ""
        }
        return servers
    }
}
