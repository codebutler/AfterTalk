// SavedServer.swift
// AfterTalkGUI
//
// Persisted server connection history (metadata in 0600 JSON, secrets in Keychain)

import Foundation
import Utilities
#if os(macOS)
import Security
#elseif !os(WASI)
import AfterTalkClient
#endif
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

    var isGuest: Bool
    var username: String
    var lastVolume: String        // Last opened volume name
    var hasSavedPassword: Bool
    /// User names on this server that have a stored login password. `nil` in an entry written by an older
    /// version, whose password may still be in the slot shared by all accounts of the server.
    var savedAccounts: [String]?
    var preferredReadOnly: Bool
    var preferredOpenInFinder: Bool
    var lastConnected: Date

    private enum CodingKeys: String, CodingKey {
        case name, transportType, host, port, interface, bonjourName
        case isGuest, username, lastVolume, hasSavedPassword, savedAccounts
        case preferredReadOnly, preferredOpenInFinder, lastConnected
    }

    init(
        name: String,
        transportType: String,
        host: String,
        port: UInt16,
        interface: String?,
        bonjourName: String? = nil,
        isGuest: Bool,
        username: String,
        lastVolume: String,
        hasSavedPassword: Bool = false,
        savedAccounts: [String]? = nil,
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
        self.isGuest = isGuest
        self.username = username
        self.lastVolume = lastVolume
        self.hasSavedPassword = hasSavedPassword
        self.savedAccounts = savedAccounts
        self.preferredReadOnly = preferredReadOnly
        self.preferredOpenInFinder = preferredOpenInFinder
        self.lastConnected = lastConnected
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        transportType = try c.decode(String.self, forKey: .transportType)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(UInt16.self, forKey: .port)
        interface = try c.decodeIfPresent(String.self, forKey: .interface)
        bonjourName = try c.decodeIfPresent(String.self, forKey: .bonjourName)
        isGuest = try c.decode(Bool.self, forKey: .isGuest)
        username = try c.decode(String.self, forKey: .username)
        lastVolume = try c.decodeIfPresent(String.self, forKey: .lastVolume) ?? ""
        hasSavedPassword = try c.decodeIfPresent(Bool.self, forKey: .hasSavedPassword) ?? false
        savedAccounts = try c.decodeIfPresent([String].self, forKey: .savedAccounts)
        preferredReadOnly = try c.decodeIfPresent(Bool.self, forKey: .preferredReadOnly) ?? false
        preferredOpenInFinder = try c.decodeIfPresent(Bool.self, forKey: .preferredOpenInFinder) ?? false
        lastConnected = try c.decode(Date.self, forKey: .lastConnected)
    }

    /// Unique key for deduplication (includes interface for EtherTalk)
    var key: String {
        switch transportType {
        case "ethertalk", "ltoudp", "aurp":
            if let iface = interface, !iface.isEmpty {
                return "\(transportType)://\(iface)@\(host):\(port)"
            }
            return "\(transportType)://\(host):\(port)"
        default:
            return "\(transportType)://\(host):\(port)"
        }
    }

    /// Legacy key without interface, used as fallback when loading Keychain secrets
    var legacyKey: String {
        "\(transportType)://\(host):\(port)"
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

/// Secret storage for server, volume, and sharing-service passwords: the Keychain on macOS and the
/// encrypted 0600 vault (`EncryptedFileCredentialStore`) in the application support folder on Linux.
/// The browser build stores nothing.
enum GUIKeychain {
    /// Passwords of services this computer runs itself. The raw value is the stored account name.
    enum ServiceSecret: String {
        case appleShare = "appleshare"
        case dialIn = "dial-in"
        case turnServer = "turn"
    }

    private static let serviceSecretService = "com.codebutler.aftertalk.gui.service"
    private static let loginService = "com.codebutler.aftertalk.gui.login"
    private static let volumeService = "com.codebutler.aftertalk.gui.volume"
    private static let proxyVolumeService = "com.codebutler.aftertalk.gui.proxy-volume"

    @discardableResult
    static func saveLoginPassword(_ password: String, account: String) -> Bool {
        save(password, service: loginService, account: account)
    }

    static func loadLoginPassword(account: String) -> String? {
        load(service: loginService, account: account)
    }

    static func deleteLoginPassword(account: String) {
        delete(service: loginService, account: account)
    }

    static func saveVolumePassword(_ password: String, account: String) {
        save(password, service: volumeService, account: account)
    }

    static func loadVolumePassword(account: String) -> String? {
        load(service: volumeService, account: account)
    }

    static func deleteVolumePassword(account: String) {
        delete(service: volumeService, account: account)
    }

    static func saveProxyVolumePassword(_ password: String, account: String) {
        save(password, service: proxyVolumeService, account: account)
    }

    static func loadProxyVolumePassword(account: String) -> String? {
        load(service: proxyVolumeService, account: account)
    }

    static func deleteProxyVolumePassword(account: String) {
        delete(service: proxyVolumeService, account: account)
    }

    /// Store a service password; an empty one removes the stored entry.
    /// - Returns: `false` when the store refused it, so the caller must not treat it as saved.
    @discardableResult
    static func saveServiceSecret(_ secret: String, for item: ServiceSecret) -> Bool {
        save(secret, service: serviceSecretService, account: item.rawValue)
    }

    static func loadServiceSecret(_ item: ServiceSecret) -> String? {
        load(service: serviceSecretService, account: item.rawValue)
    }

    #if !os(macOS) && !os(WASI)
    private static let vault = EncryptedFileCredentialStore(
        vaultURL: EncryptedFileCredentialStore.defaultVaultURL(in: SavedServerStore.applicationSupportDirectory())
    )

    private static func vaultKey(service: String, account: String) -> String {
        "\(service)#\(account)"
    }
    #endif

    @discardableResult
    private static func save(_ secret: String, service: String, account: String) -> Bool {
        #if os(macOS)
        guard let data = secret.data(using: .utf8) else { return false }
        delete(service: service, account: account)
        guard !secret.isEmpty else { return true }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
        #elseif !os(WASI)
        do {
            let key = vaultKey(service: service, account: account)
            if secret.isEmpty {
                try vault.removeSecret(forKey: key)
            } else {
                try vault.setSecret(secret, forKey: key)
            }
            return true
        } catch {
            return false
        }
        #else
        return false
        #endif
    }

    private static func load(service: String, account: String) -> String? {
        #if os(macOS)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
        #elseif !os(WASI)
        return try? vault.getSecret(forKey: vaultKey(service: service, account: account))
        #else
        return nil
        #endif
    }

    private static func delete(service: String, account: String) {
        #if os(macOS)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        #elseif !os(WASI)
        try? vault.removeSecret(forKey: vaultKey(service: service, account: account))
        #endif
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
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = baseDir.appendingPathComponent("AfterTalkGUI")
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
    ) -> [String]? {
        var accounts = previous?.savedAccounts ?? []
        var hasOldSlot = false

        // An entry from an older version may now name another account: move its password first.
        if let previous, previous.savedAccounts == nil, passwords.password(for: previous) != nil {
            if passwords.password(in: previous.passwordAccount) != nil {
                accounts.append(previous.username)
            } else {
                hasOldSlot = previous.username == server.username
            }
        }
        guard !server.isGuest else { return accounts }

        if !server.hasSavedPassword {
            passwords.delete(server.passwordAccount)
            if hasOldSlot { passwords.delete(server.key) }
        } else if !password.isEmpty {
            _ = passwords.save(password, server.passwordAccount)
        }

        accounts.removeAll { $0 == server.username }
        if passwords.password(in: server.passwordAccount) != nil {
            accounts.append(server.username)
        } else if server.hasSavedPassword, hasOldSlot {
            return nil // Nothing could be moved or saved, so keep reading the old slot.
        }
        return accounts
    }

    /// Delete the passwords of every account known for `server`, and the old per-server slot.
    private func deletePasswords(of server: SavedServer) {
        for username in Set((server.savedAccounts ?? []) + [server.username]) {
            passwords.delete(PasswordSlots.account(key: server.key, username: username))
        }
        passwords.delete(server.key)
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
        guard decoded.isComplete else {
            // The next save rewrites the file, so keep what could not be read.
            let folder = fileURL.deletingLastPathComponent()
            let backup = folder.appendingPathComponent(
                LocalNaming.uniqueName(for: "servers-unreadable.json", in: folder)
            )
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
            persist()
            return
        }

        // If a legacy file contained plaintext "password" or "volumePassword" keys,
        // scrub them from disk immediately and tighten file permissions to 0600.
        if let rawText = String(data: data, encoding: .utf8),
           rawText.contains("\"password\"") || rawText.contains("\"volumePassword\"") {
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
