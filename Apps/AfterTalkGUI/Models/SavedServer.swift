// SavedServer.swift
// AfterTalkGUI
//
// Persisted server connection history

import Foundation

/// A saved server connection with credentials
struct SavedServer: Codable, Identifiable, Equatable {
    var id: String { key }

    let name: String              // Display name (server name or host)
    let transportType: String     // "tcp", "ethertalk", "udp"
    let host: String              // TCP host or AppleTalk address string
    let port: UInt16              // TCP port or UDP port
    let interface: String?        // EtherTalk interface name

    var isGuest: Bool
    var username: String
    var password: String          // Stored in plaintext (local file) — could use Keychain later
    var lastVolume: String        // Last opened volume name
    var volumePassword: String    // Volume password if any
    var lastConnected: Date

    /// Unique key for deduplication
    var key: String {
        "\(transportType)://\(host):\(port)"
    }

    /// Human-readable connection description
    var connectionDescription: String {
        switch transportType {
        case "tcp":
            return port == 548 ? host : "\(host):\(port)"
        case "ethertalk":
            return "AT \(host)"
        case "udp":
            return "UDP \(host):\(port)"
        default:
            return host
        }
    }
}

/// Manages persisted server list
@MainActor
final class SavedServerStore {
    private(set) var servers: [SavedServer] = []
    private let fileURL: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("AfterTalkGUI")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("servers.json")
        load()
    }

    func save(server: SavedServer) {
        // Update existing or append
        if let idx = servers.firstIndex(where: { $0.key == server.key }) {
            servers[idx] = server
        } else {
            servers.insert(server, at: 0)
        }
        // Keep at most 20 saved servers
        if servers.count > 20 {
            servers = Array(servers.prefix(20))
        }
        persist()
    }

    func remove(at index: Int) {
        guard index >= 0, index < servers.count else { return }
        servers.remove(at: index)
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        servers = (try? decoder.decode([SavedServer].self, from: data)) ?? []
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(servers) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
