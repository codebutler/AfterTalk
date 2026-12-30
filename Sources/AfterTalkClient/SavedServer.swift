// SavedServer.swift
// AfterTalkClient
//
// Persisted server connection history.
//
// Passwords are held in the Keychain, not in this file. `password` and
// `volumePassword` are in-memory only: they are populated from the Keychain on
// load and written back to it on save, and are deliberately absent from the
// encoded JSON.

public import Foundation
import Utilities

/// A saved server connection with credentials
public struct SavedServer: Codable, Identifiable, Equatable, Sendable {
    public var id: String { key }

    public let name: String              // Display name (server name or host)
    public let transportType: String     // "tcp", "ethertalk"
    public let host: String              // TCP host or AppleTalk address string
    public let port: UInt16              // TCP port
    public let interface: String?        // EtherTalk interface name

    public var isGuest: Bool
    public var username: String
    public var password: String          // Keychain-backed; never encoded to disk
    public var lastVolume: String        // Last opened volume name
    public var volumePassword: String    // Keychain-backed; never encoded to disk
    public var lastConnected: Date

    /// Unique key for deduplication, and the Keychain account prefix.
    public var key: String {
        "\(transportType)://\(host):\(port)"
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
        self.isGuest = isGuest
        self.username = username
        self.password = password
        self.lastVolume = lastVolume
        self.volumePassword = volumePassword
        self.lastConnected = lastConnected
    }

    private enum CodingKeys: String, CodingKey {
        case name, transportType, host, port, interface
        case isGuest, username, lastVolume, lastConnected
        // Legacy plaintext keys. Decoded so an existing file can be migrated;
        // never encoded again.
        case password, volumePassword
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        transportType = try container.decode(String.self, forKey: .transportType)
        host = try container.decode(String.self, forKey: .host)
        port = try container.decode(UInt16.self, forKey: .port)
        interface = try container.decodeIfPresent(String.self, forKey: .interface)
        isGuest = try container.decode(Bool.self, forKey: .isGuest)
        username = try container.decode(String.self, forKey: .username)
        lastVolume = try container.decode(String.self, forKey: .lastVolume)
        lastConnected = try container.decode(Date.self, forKey: .lastConnected)
        // Present only in files written before Keychain storage.
        password = try container.decodeIfPresent(String.self, forKey: .password) ?? ""
        volumePassword = try container.decodeIfPresent(String.self, forKey: .volumePassword) ?? ""
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(transportType, forKey: .transportType)
        try container.encode(host, forKey: .host)
        try container.encode(port, forKey: .port)
        try container.encodeIfPresent(interface, forKey: .interface)
        try container.encode(isGuest, forKey: .isGuest)
        try container.encode(username, forKey: .username)
        try container.encode(lastVolume, forKey: .lastVolume)
        try container.encode(lastConnected, forKey: .lastConnected)
        // password and volumePassword are intentionally not encoded.
    }

    /// True when this record still carries a plaintext secret that has not been
    /// moved into the Keychain.
    var hasPlaintextSecret: Bool {
        !password.isEmpty || !volumePassword.isEmpty
    }
}

/// Manages persisted server list
@MainActor
public final class SavedServerStore {
    public private(set) var servers: [SavedServer] = []
    private let fileURL: URL

    /// The most recent credential-storage failure, for the UI to surface.
    ///
    /// A Keychain write can fail (denied access, locked keychain). When it
    /// does, the user needs to know their password was not saved rather than
    /// discovering it at the next connection.
    public private(set) var lastCredentialError: String?

    /// Where the secrets live. Injectable so the migration can be tested
    /// without writing to the developer's own login keychain.
    private let credentials: any CredentialStoring

    /// Opens the store at an explicit location.
    public init(fileURL: URL, credentials: any CredentialStoring) {
        self.fileURL = fileURL
        self.credentials = credentials
        load()
    }

    #if canImport(Security)
    /// Opens the store at its usual place in Application Support, backed by the
    /// login keychain.
    public convenience init() {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("AfterTalkGUI")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.init(
            fileURL: dir.appendingPathComponent("servers.json"),
            credentials: KeychainCredentials())
    }
    #endif

    public func clearCredentialError() {
        lastCredentialError = nil
    }

    public func save(server: SavedServer) {
        // Write the secrets first. If the Keychain refuses, the record is still
        // saved without them: losing a stored password is recoverable, losing
        // the server entry as well is just worse.
        do {
            try credentials.set(
                server.password, serverKey: server.key, kind: .loginPassword)
            try credentials.set(
                server.volumePassword, serverKey: server.key, kind: .volumePassword)
            lastCredentialError = nil
        } catch {
            lastCredentialError =
                "Could not save the password to the Keychain: \(error.localizedDescription)"
        }

        if let idx = servers.firstIndex(where: { $0.key == server.key }) {
            servers[idx] = server
        } else {
            servers.insert(server, at: 0)
        }
        // Keep at most 20 saved servers
        if servers.count > 20 {
            let dropped = servers.suffix(from: 20)
            for stale in dropped {
                try? credentials.removeAll(serverKey: stale.key)
            }
            servers = Array(servers.prefix(20))
        }
        persist()
    }

    public func remove(at index: Int) {
        guard index >= 0, index < servers.count else { return }
        let removed = servers.remove(at: index)
        try? credentials.removeAll(serverKey: removed.key)
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = LossyJSONArray.decode(SavedServer.self, from: data, using: decoder)
        // The next save writes only the readable records, so keep the original.
        if decoded.unreadableCount > 0 { LossyJSONArray.keepOriginal(of: fileURL) }
        var loaded = decoded.elements

        migratePlaintextSecrets(in: &loaded)

        // Fill in secrets from the Keychain for records that have none inline.
        for index in loaded.indices {
            if loaded[index].password.isEmpty {
                loaded[index].password = credentials.get(
                    serverKey: loaded[index].key, kind: .loginPassword)
            }
            if loaded[index].volumePassword.isEmpty {
                loaded[index].volumePassword = credentials.get(
                    serverKey: loaded[index].key, kind: .volumePassword)
            }
        }

        servers = loaded
    }

    /// Moves any plaintext secrets found in the on-disk file into the Keychain.
    ///
    /// A plaintext value is removed only after its Keychain write has
    /// succeeded, and the file is only rewritten if at least one record
    /// migrated. Interrupting this leaves the untouched records still in
    /// plaintext, so the next launch simply migrates them — the operation is
    /// repeatable and never loses a credential.
    private func migratePlaintextSecrets(in loaded: inout [SavedServer]) {
        var migratedAny = false
        var anyFailed = false

        for index in loaded.indices where loaded[index].hasPlaintextSecret {
            let key = loaded[index].key
            do {
                if !loaded[index].password.isEmpty {
                    try credentials.set(
                        loaded[index].password, serverKey: key, kind: .loginPassword)
                }
                if !loaded[index].volumePassword.isEmpty {
                    try credentials.set(
                        loaded[index].volumePassword, serverKey: key, kind: .volumePassword)
                }
                migratedAny = true
            } catch {
                // Keep the plaintext value in memory and on disk; it is the
                // only copy. The next launch retries.
                anyFailed = true
                lastCredentialError =
                    "Could not move a saved password into the Keychain: "
                    + error.localizedDescription
            }
        }

        // Rewriting the file is what erases the plaintext, and it erases all of
        // it at once. Only do that when every secret reached the Keychain;
        // otherwise leave the file alone and retry on the next launch, so a
        // partial failure cannot destroy a credential that was not copied.
        if migratedAny && !anyFailed {
            // Re-encoding drops the plaintext keys, because `encode(to:)` never
            // writes them.
            servers = loaded
            persist()
        }
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(servers) else { return }
        // Owner-only permissions: the file no longer holds secrets, but it does
        // list every server and account name the user connects to.
        try? data.writeAtomicallyIfSupported(to: fileURL)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
