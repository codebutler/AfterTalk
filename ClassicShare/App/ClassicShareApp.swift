// ClassicShareApp.swift
// ClassicShare
//
// Main application entry point for ClassicShare
// A native macOS app for mounting AFP 2.1/2.2 shares from vintage Macs

import SwiftUI

@main
struct ClassicShareApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
                .onAppear {
                    // Auto-start proxy for testing
                    // TODO: Make this configurable via UI
                    Task {
                        do {
                            try appState.proxyService.start(
                                forwardingTo: "192.168.180.103",
                                port: 548,
                                localPort: 5548
                            )
                        } catch {
                            print("Failed to start proxy: \(error)")
                        }
                    }
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Connect to Server...") {
                    appState.showConnectSheet = true
                }
                .keyboardShortcut("k", modifiers: .command)
            }
        }

        Settings {
            SettingsView()
        }
    }
}

// MARK: - App State

/// Global application state
@MainActor
class AppState: ObservableObject {
    /// Whether to show the connect sheet
    @Published var showConnectSheet = false

    /// Currently mounted volumes
    @Published var mountedVolumes: [MountedVolume] = []

    /// Saved server connections
    @Published var savedServers: [SavedServer] = []

    /// Current connection status
    @Published var connectionStatus: ConnectionStatus = .disconnected

    /// Error message to display
    @Published var errorMessage: String?

    /// AFP proxy service for FSKit extension
    let proxyService = AFPProxyService()

    init() {
        loadSavedServers()
    }

    // MARK: - Proxy Management

    /// Start the proxy for a server, returns the localhost mount URL
    func startProxy(forServer server: SavedServer) throws -> URL {
        // Stop any existing proxy
        proxyService.stop()

        // Start new proxy
        try proxyService.start(forwardingTo: server.host, port: server.port)

        // Wait briefly for port assignment
        guard let url = proxyService.mountURL else {
            throw ProxyError.notRunning
        }

        return url
    }

    /// Get mount URL with credentials for FSKit
    func getMountURL(for server: SavedServer, username: String, password: String) throws -> URL {
        let baseURL = try startProxy(forServer: server)

        // Build URL with credentials
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.user = username
        components.password = password

        guard let url = components.url else {
            throw ProxyError.notRunning
        }

        return url
    }

    // MARK: - Server Management

    func loadSavedServers() {
        // Load from UserDefaults
        if let data = UserDefaults.standard.data(forKey: "savedServers"),
           let servers = try? JSONDecoder().decode([SavedServer].self, from: data) {
            savedServers = servers
        }
    }

    func saveSavedServers() {
        if let data = try? JSONEncoder().encode(savedServers) {
            UserDefaults.standard.set(data, forKey: "savedServers")
        }
    }

    func addSavedServer(_ server: SavedServer) {
        // Remove existing with same host
        savedServers.removeAll { $0.host == server.host && $0.port == server.port }
        savedServers.insert(server, at: 0)
        saveSavedServers()
    }

    func removeSavedServer(_ server: SavedServer) {
        savedServers.removeAll { $0.id == server.id }
        saveSavedServers()
    }
}

// MARK: - Connection Status

enum ConnectionStatus: Equatable {
    case disconnected
    case connecting
    case connected(serverName: String)
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}
