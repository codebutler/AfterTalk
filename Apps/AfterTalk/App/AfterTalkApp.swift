// AfterTalkApp.swift
// AfterTalk
//
// Main application entry point for AfterTalk
// A native macOS app for mounting AFP 2.1/2.2 shares from vintage Macs

import SwiftUI
import AppKit
@preconcurrency import FSKit

@main
struct AfterTalkApp: App {
    @StateObject private var appState = AppState()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup {
            ContentView()
                .platinumWindow(title: "AfterTalk") {
                    // Toolbar content
                    PlatinumToolbarButton(title: "Connect", systemImage: "network") {
                        appState.showConnectSheet = true
                    }
                    PlatinumToolbarButton(title: "Refresh", systemImage: "arrow.clockwise") {
                        appState.refreshMountedVolumes()
                    }
                }
                .environmentObject(appState)
        }
        // Window chrome is handled by PlatinumWindow (borderless window with custom title bar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Connect to Server...") {
                    appState.showConnectSheet = true
                }
                .keyboardShortcut("k", modifiers: .command)
            }
            CommandGroup(after: .windowArrangement) {
                Divider()
                Button("XPC Log") {
                    openWindow(id: "xpc-log")
                }
                .keyboardShortcut("l", modifiers: .command)
            }
        }

        // XPC Log Window
        Window("XPC Log", id: "xpc-log") {
            XPCLogView(logService: XPCLogService.shared)
        }
        .defaultSize(width: 700, height: 400)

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

    /// AppleTalk server discovery service
    let discoveryService = AppleTalkDiscoveryService()

    /// Volume observer for tracking mount/unmount events
    private var volumeObserver: VolumeObserver?

    /// Our FSKit extension bundle identifier
    static let extensionBundleID = "com.codebutler.aftertalk.fs"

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

    /// Refresh the list of mounted volumes off the main actor (supports aft://, aft+at://, aft+udp://)
    func refreshMountedVolumes() {
        Task.detached { [weak self] in
            let volumes = Self.scanMountedVolumes()
            await MainActor.run {
                self?.mountedVolumes = volumes
            }
        }
    }

    private nonisolated static func scanMountedVolumes() -> [MountedVolume] {
        var newVolumes: [MountedVolume] = []

        var mountCount = getfsstat(nil, 0, MNT_NOWAIT)
        guard mountCount > 0 else { return [] }

        var mounts = Array<Darwin.statfs>(repeating: Darwin.statfs(), count: Int(mountCount))
        mountCount = getfsstat(&mounts, Int32(MemoryLayout<Darwin.statfs>.stride * Int(mountCount)), MNT_NOWAIT)
        guard mountCount > 0 else { return [] }

        for var mount in mounts.prefix(Int(mountCount)) {
            let mntFromName = withUnsafePointer(to: &mount.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }

            let mountPath = withUnsafePointer(to: &mount.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }

            guard mntFromName.hasPrefix("aft://") ||
                  mntFromName.hasPrefix("aft+at://") ||
                  mntFromName.hasPrefix("aft+udp://") else {
                continue
            }

            let volumeURL = URL(filePath: mountPath)
            let resourceKeys: Set<URLResourceKey> = [
                .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeIsReadOnlyKey
            ]
            let resourceValues = try? volumeURL.resourceValues(forKeys: resourceKeys)
            let volumeName = resourceValues?.volumeName ?? volumeURL.lastPathComponent

            let serverHost: String
            let serverPort: UInt16
            if let url = URL(string: mntFromName) {
                if url.scheme == "aft+at" || url.scheme == "aft+udp" {
                    let pathParts = url.pathComponents.filter { $0 != "/" }
                    serverHost = pathParts.first ?? (url.host ?? mntFromName)
                    serverPort = 0
                } else {
                    serverHost = url.host ?? mntFromName
                    serverPort = UInt16(url.port ?? 548)
                }
            } else {
                serverHost = mntFromName
                serverPort = 548
            }

            let volume = MountedVolume(
                name: volumeName,
                serverHost: serverHost,
                serverPort: serverPort,
                mountPoint: volumeURL,
                isReadOnly: resourceValues?.volumeIsReadOnly ?? false,
                hasPassword: false,
                totalBytes: UInt64(max(0, resourceValues?.volumeTotalCapacity ?? 0)),
                freeBytes: UInt64(max(0, resourceValues?.volumeAvailableCapacity ?? 0)),
                mountedAt: Date()
            )
            newVolumes.append(volume)
        }

        return newVolumes
    }

    // MARK: - Server Management

    func loadSavedServers() {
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
