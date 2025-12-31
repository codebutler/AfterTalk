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

    init() {
        loadSavedServers()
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
