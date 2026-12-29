// SavedServer.swift
// AfterTalkGUI
//
// Persisted server connection history (metadata in 0600 JSON, secrets in Keychain)

import Foundation
import Utilities
#if os(macOS)
import Security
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
    var preferredReadOnly: Bool
    var preferredOpenInFinder: Bool
    var lastConnected: Date

    private enum CodingKeys: String, CodingKey {
        case name, transportType, host, port, interface, bonjourName
        case isGuest, username, lastVolume, hasSavedPassword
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

/// Keychain storage for AfterTalkGUI server and volume passwords.
enum GUIKeychain {
    private static let loginService = "com.codebutler.aftertalk.gui.login"
    private static let volumeService = "com.codebutler.aftertalk.gui.volume"
    private static let proxyVolumeService = "com.codebutler.aftertalk.gui.proxy-volume"

    static func saveLoginPassword(_ password: String, account: String) {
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

    private static func save(_ secret: String, service: String, account: String) {
        #if os(macOS)
        guard let data = secret.data(using: .utf8) else { return }
        delete(service: service, account: account)
        guard !secret.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        SecItemAdd(query as CFDictionary, nil)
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
        #endif
    }
}

/// Manages persisted server list
@MainActor
final class SavedServerStore {
    private(set) var servers: [SavedServer] = []
    private let fileURL: URL

    init() {
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = baseDir.appendingPathComponent("AfterTalkGUI")
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        fileURL = dir.appendingPathComponent("servers.json")
        load()
    }

    /// Replaces the in-memory saved server list for automated screenshot QA without touching disk.
    func seedDemo(_ demoServers: [SavedServer]) {
        servers = demoServers
    }

    func save(server: SavedServer, password: String?, volumePassword: String?) {
        if let password, !password.isEmpty {
            GUIKeychain.saveLoginPassword(password, account: server.key)
        } else if !server.hasSavedPassword {
            GUIKeychain.deleteLoginPassword(account: server.key)
        }

        if let volumePassword, !volumePassword.isEmpty {
            GUIKeychain.saveVolumePassword(volumePassword, account: server.key)
        } else if !server.hasSavedPassword {
            GUIKeychain.deleteVolumePassword(account: server.key)
        }

        if let idx = servers.firstIndex(where: { $0.key == server.key }) {
            servers[idx] = server
        } else {
            servers.insert(server, at: 0)
        }
        // Keep at most 20 saved servers
        if servers.count > 20 {
            let dropped = servers[20...]
            for old in dropped {
                GUIKeychain.deleteLoginPassword(account: old.key)
                GUIKeychain.deleteVolumePassword(account: old.key)
            }
            servers = Array(servers.prefix(20))
        }
        persist()
    }

    func remove(at index: Int) {
        guard index >= 0, index < servers.count else { return }
        let removed = servers.remove(at: index)
        GUIKeychain.deleteLoginPassword(account: removed.key)
        GUIKeychain.deleteVolumePassword(account: removed.key)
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
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        servers = (try? decoder.decode([SavedServer].self, from: data)) ?? []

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
