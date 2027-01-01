// SavedServer.swift
// AfterTalkClient
//
// A server connection saved by the desktop app.
//
// Passwords are in ``SavedPasswordStore``, not in servers.json. `password` and `volumePassword`
// exist only in memory and are deliberately absent from the encoded JSON.

public import Foundation

/// A saved server connection with credentials
public struct SavedServer: Codable, Identifiable, Equatable, Sendable {
    public var id: String { key }

    public let name: String              // Display name (server name or host)
    public let transportType: String     // "tcp", "ethertalk"
    public let host: String              // TCP host or AppleTalk address string
    public let port: UInt16              // TCP port
    public let interface: String?        // EtherTalk interface name
    /// UDP port of this computer for an AURP tunnel, if it isn't the usual one. The peer is `interface` and `port`.
    public var aurpLocalPort: UInt16?

    public var isGuest: Bool
    public var username: String
    public var password: String = ""     // From SavedPasswordStore; never encoded to disk
    public var lastVolume: String        // Last opened volume name
    public var volumePassword: String = "" // From SavedPasswordStore; never encoded to disk
    public var lastConnected: Date

    /// Unique key for deduplication, and the prefix of the names its passwords are stored under.
    /// The desktop app builds the same key. For AppleTalk it includes the interface, because the
    /// same address can belong to different Macs on different networks.
    public var key: String {
        if ["ethertalk", "ltoudp", "aurp"].contains(transportType), let interface, !interface.isEmpty {
            return "\(transportType)://\(interface)@\(host):\(port)"
        }
        return "\(transportType)://\(host):\(port)"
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
        aurpLocalPort: UInt16? = nil,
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
        self.aurpLocalPort = aurpLocalPort
        self.isGuest = isGuest
        self.username = username
        self.password = password
        self.lastVolume = lastVolume
        self.volumePassword = volumePassword
        self.lastConnected = lastConnected
    }

    private enum CodingKeys: String, CodingKey {
        case name, transportType, host, port, interface, aurpLocalPort
        case isGuest, username, lastVolume, lastConnected
        // `password` and `volumePassword` are left out on purpose: they are never written here.
    }
}

extension SavedServer {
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
