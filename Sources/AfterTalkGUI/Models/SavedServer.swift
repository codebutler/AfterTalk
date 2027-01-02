// SavedServer.swift
// AfterTalkGUI
//
// Persisted server connection history (metadata in 0600 JSON, secrets in Keychain)

import AppleTalkCore
import Foundation
import Utilities
import AfterTalkClient
import SwiftImGui

/// A saved server connection (credentials stored in macOS Keychain, never in JSON)
struct SavedServer: Codable, Identifiable, Equatable {
    var id: String { key }

    let name: String              // Display name (server name or host)
    let transportType: String     // "tcp", "ethertalk", "ltoudp", "aurp"
    let host: String              // TCP host or AppleTalk address string
    let port: UInt16              // TCP port
    let interface: String?        // EtherTalk interface name
    let bonjourName: String?      // Bonjour service instance name (for TCP/IP servers)
    /// UDP port of this computer for an AURP tunnel, if it isn't the usual one.
    var aurpLocalPort: UInt16?
    /// The AppleTalk zone it was found in, or `nil` when that is not known. Names are only unique in one zone.
    var zone: String?

    var isGuest: Bool
    var username: String
    var lastVolume: String        // Last opened volume name
    var hasSavedPassword: Bool
    /// User names on this server that have a stored login password.
    var savedAccounts: [String]
    var preferredReadOnly: Bool
    var preferredOpenInFinder: Bool
    var lastConnected: Date

    init(
        name: String,
        transportType: String,
        host: String,
        port: UInt16,
        interface: String?,
        bonjourName: String? = nil,
        aurpLocalPort: UInt16? = nil,
        zone: String? = nil,
        isGuest: Bool,
        username: String,
        lastVolume: String,
        hasSavedPassword: Bool = false,
        savedAccounts: [String] = [],
        preferredReadOnly: Bool = false,
        preferredOpenInFinder: Bool = false,
        lastConnected: Date = Date()
    ) {
        self.name = name
        self.transportType = transportType
        self.host = host
        self.port = port
        self.interface = interface
        self.bonjourName = bonjourName
        self.aurpLocalPort = aurpLocalPort
        self.zone = Self.knownZone(zone)
        self.isGuest = isGuest
        self.username = username
        self.lastVolume = lastVolume
        self.hasSavedPassword = hasSavedPassword
        self.savedAccounts = savedAccounts
        self.preferredReadOnly = preferredReadOnly
        self.preferredOpenInFinder = preferredOpenInFinder
        self.lastConnected = lastConnected
    }

    /// `zone`, or `nil` for "*", which only means the zone of the computer that asks.
    static func knownZone(_ zone: String?) -> String? {
        zone.flatMap { $0.isEmpty || $0 == "*" ? nil : $0 }
    }

    /// Whether a server found in `other` can be this one. It can when either zone is not known.
    func canBe(inZone other: String?) -> Bool {
        guard let zone, let other = Self.knownZone(other) else { return true }
        return zone.caseInsensitiveCompare(other) == .orderedSame
    }

    /// Tells saved servers apart. An AppleTalk server is known by its network, zone and name, since its address
    /// can be another one after each start.
    var key: String {
        switch transportType {
        case "ethertalk", "ltoudp", "tashtalk", "aurp":
            "\(transportType)://\(interface ?? ""):\(port)/\(zone.map { "\($0.lowercased()):" } ?? "")\(name.lowercased())"
        default:
            "\(transportType)://\(host):\(port)"
        }
    }

    /// The network it is on, as one text with everything that a connection needs: LToUDP and AURP have ports
    /// too. `nil` for TCP/IP.
    var networkInterface: String? {
        switch transportType {
        case "tcp":
            nil
        case "ltoudp":
            LToUDPConstants.interfaceString(
                group: interface.flatMap { $0.isEmpty ? nil : $0 } ?? LToUDPConstants.defaultMulticastGroup,
                port: port > 0 ? port : LToUDPConstants.defaultPort)
        case "aurp":
            AURPConstants.interfaceString(
                peerHost: interface ?? "", peerPort: port > 0 ? port : AURPConstants.defaultPort,
                localPort: aurpLocalPort ?? AURPConstants.defaultPort)
        default:
            interface
        }
    }

    /// Where an AppleTalk server is now, chosen from the servers that were found with its name. At another address
    /// than the saved one, it must be the only one, and in the saved zone: other zones can have a server with the
    /// same name.
    static func currentAddress(
        savedAs host: String, zone: String?, among found: [(address: AppleTalkAddress, zone: String?)]
    ) -> AppleTalkAddress? {
        func text(_ address: AppleTalkAddress) -> String { "\(address.network).\(address.node).\(address.socket)" }
        if let same = found.first(where: { text($0.address) == host }) { return same.address }
        guard found.count == 1, knownZone(found[0].zone)?.lowercased() == zone?.lowercased() else { return nil }
        return found[0].address
    }

    /// Slot that holds the login password of this entry's account.
    var passwordAccount: String {
        PasswordSlots.account(key: key, username: username)
    }

    /// Human-readable connection description
    var connectionDescription: String {
        switch transportType {
        case "tcp":
            return port == 548 ? host : "\(host):\(port)"
        case "ethertalk":
            if let iface = interface, !iface.isEmpty {
                if PeerAppleTalkNode.isPeerInterface(iface) { return "AppleTalk \(host), Peer Sharing" }
                return "AppleTalk \(host) on \(iface)"
            }
            return "AppleTalk \(host)"
        case "ltoudp":
            return "LToUDP \(host)"
        case "aurp":
            if let peer = interface, !peer.isEmpty {
                return "AURP \(host) via \(peer)"
            }
            return "AURP \(host)"
        default:
            return host
        }
    }
}

/// Secret storage for server, volume, and sharing-service passwords. `SavedPasswordStore`, which the CLI
/// and the MCP server also use, keeps them.
enum GUIKeychain {
    /// Passwords of services this computer runs itself. The raw value is the stored account name.
    enum ServiceSecret: String {
        case appleShare = "appleshare"
        case dialIn = "dial-in"
        case turnServer = "turn"
        case netBootApple2 = "netboot-apple2"
    }

    private static let store = SavedPasswordStore.app

    @discardableResult
    static func saveLoginPassword(_ password: String, account: String) -> Bool {
        store.save(password, .login, account: account)
    }

    static func loadLoginPassword(account: String) -> String? {
        store.load(.login, account: account)
    }

    static func deleteLoginPassword(account: String) {
        store.delete(.login, account: account)
    }

    @discardableResult
    static func saveVolumePassword(_ password: String, account: String) -> Bool {
        store.save(password, .volume, account: account)
    }

    static func loadVolumePassword(account: String) -> String? {
        store.load(.volume, account: account)
    }

    static func deleteVolumePassword(account: String) {
        store.delete(.volume, account: account)
    }

    @discardableResult
    static func saveProxyVolumePassword(_ password: String, account: String) -> Bool {
        store.save(password, .proxyVolume, account: account)
    }

    static func loadProxyVolumePassword(account: String) -> String? {
        store.load(.proxyVolume, account: account)
    }

    static func deleteProxyVolumePassword(account: String) {
        store.delete(.proxyVolume, account: account)
    }

    /// Store a service password; an empty one removes the stored entry.
    /// - Returns: `false` when the store refused it, so the caller must not treat it as saved.
    @discardableResult
    static func saveServiceSecret(_ secret: String, for item: ServiceSecret) -> Bool {
        store.save(secret, .ownService, account: item.rawValue)
    }

    static func loadServiceSecret(_ item: ServiceSecret) -> String? {
        store.load(.ownService, account: item.rawValue)
    }
}

/// Reading and trimming rules for `servers.json`.
enum SavedServerFile {
    /// Largest number of remembered servers.
    static let limit = 20

    /// Decodes to `nil` instead of failing the whole array.
    private struct Lossy: Decodable {
        let server: SavedServer?
        init(from decoder: any Decoder) throws {
            server = try? SavedServer(from: decoder)
        }
    }

    /// Decode every readable entry. `isComplete` is `false` when anything had to be skipped.
    static func decode(_ data: Data) -> (servers: [SavedServer], isComplete: Bool) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let entries = try? decoder.decode([Lossy].self, from: data) else { return ([], false) }
        let servers = entries.compactMap(\.server)
        return (servers, servers.count == entries.count)
    }

    /// Keys of the least recently used servers beyond `limit`, never including `current`.
    static func keysToEvict(from servers: [SavedServer], keeping current: String) -> [String] {
        guard servers.count > limit else { return [] }
        return servers
            .filter { $0.key != current }
            .sorted { $0.lastConnected < $1.lastConnected }
            .prefix(servers.count - limit)
            .map(\.key)
    }
}

/// Manages persisted server list
@MainActor
final class SavedServerStore {
    private(set) var servers: [SavedServer] = []
    private let fileURL: URL
    private let passwords: PasswordSlots

    init(fileURL: URL? = nil, passwords: PasswordSlots = .login) {
        self.fileURL = fileURL
            ?? Self.applicationSupportDirectory().appendingPathComponent("servers.json")
        self.passwords = passwords
        load()
    }

    /// Per-user settings folder, created with mode 0700 when missing.
    nonisolated static func applicationSupportDirectory() -> URL {
        let dir = SavedPasswordStore.applicationSupportDirectory()
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return dir
    }

    /// Replaces the in-memory saved server list for automated screenshot QA without touching disk.
    func seedDemo(_ demoServers: [SavedServer]) {
        servers = demoServers
    }

    func save(server: SavedServer, password: String?, volumePassword: String?) {
        var server = server
        let previous = servers.first { $0.key == server.key }
        server.savedAccounts = updateAccounts(for: server, previous: previous, password: password ?? "")

        if let volumePassword, !volumePassword.isEmpty {
            GUIKeychain.saveVolumePassword(volumePassword, account: server.key)
        } else if !server.hasSavedPassword, previous?.passwordAccount == server.passwordAccount {
            GUIKeychain.deleteVolumePassword(account: server.key)
        }

        if let idx = servers.firstIndex(where: { $0.key == server.key }) {
            servers[idx] = server
        } else {
            servers.insert(server, at: 0)
        }
        for key in SavedServerFile.keysToEvict(from: servers, keeping: server.key) {
            servers.filter { $0.key == key }.forEach(deletePasswords(of:))
            servers.removeAll { $0.key == key }
        }
        persist()
    }

    /// Store or delete the password of the account `server` names, leaving other accounts alone.
    /// - Returns: the new `SavedServer.savedAccounts`.
    private func updateAccounts(
        for server: SavedServer, previous: SavedServer?, password: String
    ) -> [String] {
        var accounts = previous?.savedAccounts ?? []

        guard !server.isGuest else { return accounts }

        if !server.hasSavedPassword {
            passwords.delete(server.passwordAccount)
        } else if !password.isEmpty {
            _ = passwords.save(password, server.passwordAccount)
        }

        accounts.removeAll { $0 == server.username }
        if passwords.load(server.passwordAccount) != nil {
            accounts.append(server.username)
        }
        return accounts
    }

    /// Delete the passwords of every account known for `server`.
    private func deletePasswords(of server: SavedServer) {
        for username in Set(server.savedAccounts + [server.username]) {
            passwords.delete(PasswordSlots.account(key: server.key, username: username))
        }
        GUIKeychain.deleteVolumePassword(account: server.key)
    }

    func remove(at index: Int) {
        guard index >= 0, index < servers.count else { return }
        deletePasswords(of: servers.remove(at: index))
        persist()
    }

    func deferredRemove(key: String) {
        DeferredActionQueue.shared.enqueue { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let idx = self.servers.firstIndex(where: { $0.key == key }) else { return }
                self.remove(at: idx)
            }
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoded = SavedServerFile.decode(data)
        servers = decoded.servers
        if !decoded.isComplete {
            // The next save rewrites the file, so keep what could not be read.
            let folder = fileURL.deletingLastPathComponent()
            let backup = folder.appendingPathComponent(
                LocalNaming.uniqueName(for: "servers-unreadable.json", in: folder)
            )
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
            persist()
        }
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(servers) else { return }
        try? data.writeAtomicallyIfSupported(to: fileURL)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
