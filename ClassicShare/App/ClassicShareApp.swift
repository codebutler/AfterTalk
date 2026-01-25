// ClassicShareApp.swift
// ClassicShare
//
// Main application entry point for ClassicShare
// A native macOS app for mounting AFP 2.1/2.2 shares from vintage Macs

import SwiftUI
import AppKit
@preconcurrency import FSKit

@main
struct ClassicShareApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .platinumWindow(title: "ClassicShare") {
                    // Toolbar content
                    PlatinumToolbarButton(title: "Connect", systemImage: "network") {
                        appState.showConnectSheet = true
                    }
                    PlatinumToolbarButton(title: "Refresh", systemImage: "arrow.clockwise") {
                        appState.refreshMountedVolumes()
                    }
                }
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
        // Window chrome is handled by PlatinumWindow (borderless window with custom title bar)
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

    /// Server to pre-populate in connect sheet (when opening from saved server)
    @Published var serverToConnect: SavedServer?

    /// Currently mounted volumes
    @Published var mountedVolumes: [MountedVolume] = []

    /// Saved server connections
    @Published var savedServers: [SavedServer] = []

    /// Current connection status
    @Published var connectionStatus: ConnectionStatus = .disconnected

    /// Error message to display
    @Published var errorMessage: String?

    /// FSKit extension status
    @Published var extensionStatus: ExtensionStatus = .checking

    /// AFP proxy service for FSKit extension
    let proxyService = AFPProxyService()

    /// Volume observer for tracking mount/unmount events
    private var volumeObserver: VolumeObserver?

    /// Our FSKit extension bundle identifier
    static let extensionBundleID = "com.retromount.app.fs"

    init() {
        loadSavedServers()
        setupVolumeObserver()
        Task {
            await refreshExtensionStatus()
        }
    }

    /// Check the FSKit extension status
    func refreshExtensionStatus() async {
        do {
            let extensions = try await FSClient.shared.installedExtensions

            // Find our extension
            if let ourExtension = extensions.first(where: { $0.bundleIdentifier == Self.extensionBundleID }) {
                if ourExtension.isEnabled {
                    extensionStatus = .enabled
                } else {
                    extensionStatus = .disabled
                }
            } else {
                extensionStatus = .notInstalled
            }
        } catch {
            extensionStatus = .error(error.localizedDescription)
        }
    }

    private func setupVolumeObserver() {
        volumeObserver = VolumeObserver { [weak self] in
            self?.refreshMountedVolumes()
        }
        refreshMountedVolumes()
    }

    /// Refresh the list of mounted volumes
    func refreshMountedVolumes() {
        var newVolumes: [MountedVolume] = []

        // Use getfsstat to enumerate all mounted filesystems
        var mountCount = getfsstat(nil, 0, MNT_NOWAIT)
        guard mountCount > 0 else {
            mountedVolumes = []
            return
        }

        var mounts = Array<Darwin.statfs>(repeating: Darwin.statfs(), count: Int(mountCount))
        mountCount = getfsstat(&mounts, Int32(MemoryLayout<Darwin.statfs>.stride * Int(mountCount)), MNT_NOWAIT)

        for var mount in mounts.prefix(Int(mountCount)) {
            // Get mount source (e.g., "csafp://host/volume")
            let mntFromName = withUnsafePointer(to: &mount.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }

            // Get mount point
            let mountPath = withUnsafePointer(to: &mount.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }

            // Only include csafp:// mounts (our FSKit extension)
            guard mntFromName.hasPrefix("csafp://") else {
                continue
            }

            let volumeURL = URL(filePath: mountPath)

            // Try to get volume name from URL resource values, fall back to mount path
            let resourceKeys: Set<URLResourceKey> = [
                .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeIsReadOnlyKey
            ]
            let resourceValues = try? volumeURL.resourceValues(forKeys: resourceKeys)
            let volumeName = resourceValues?.volumeName ?? volumeURL.lastPathComponent

            // Parse host from csafp:// URL
            let serverHost: String
            if let url = URL(string: mntFromName), let host = url.host {
                serverHost = host
            } else {
                serverHost = mntFromName
            }

            let volume = MountedVolume(
                name: volumeName,
                serverHost: serverHost,
                serverPort: 548,
                mountPoint: volumeURL,
                isReadOnly: resourceValues?.volumeIsReadOnly ?? false,
                hasPassword: false,
                totalBytes: UInt64(resourceValues?.volumeTotalCapacity ?? 0),
                freeBytes: UInt64(resourceValues?.volumeAvailableCapacity ?? 0),
                mountedAt: Date()
            )
            newVolumes.append(volume)
        }

        mountedVolumes = newVolumes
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

// MARK: - Extension Status

enum ExtensionStatus: Equatable {
    case checking
    case enabled
    case disabled
    case notInstalled
    case error(String)

    var statusText: String {
        switch self {
        case .checking:
            return "Checking..."
        case .enabled:
            return "Enabled"
        case .disabled:
            return "Disabled"
        case .notInstalled:
            return "Not Installed"
        case .error(let message):
            return "Error: \(message)"
        }
    }

    var statusColor: NSColor {
        switch self {
        case .checking:
            return .secondaryLabelColor
        case .enabled:
            return .systemGreen
        case .disabled, .notInstalled:
            return .systemOrange
        case .error:
            return .systemRed
        }
    }

    var isWorking: Bool {
        self == .enabled
    }
}

// MARK: - Volume Observer

/// Observes NSWorkspace for volume mount/unmount events
class VolumeObserver {
    private let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange

        // Observe mount notifications
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(volumesChanged),
            name: NSWorkspace.didMountNotification,
            object: nil
        )

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(volumesChanged),
            name: NSWorkspace.didUnmountNotification,
            object: nil
        )
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func volumesChanged(_ notification: Notification) {
        let callback = onChange
        Task { @MainActor in
            callback()
        }
    }
}
