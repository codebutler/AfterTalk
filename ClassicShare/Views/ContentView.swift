// ContentView.swift
// ClassicShare
//
// Main window content

import SwiftUI

struct ContentView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        NavigationSplitView {
            SidebarView()
        } detail: {
            DetailView()
        }
        .sheet(isPresented: $appState.showConnectSheet) {
            ConnectView()
                .environmentObject(appState)
        }
        .alert("Error", isPresented: Binding(
            get: { appState.errorMessage != nil },
            set: { if !$0 { appState.errorMessage = nil } }
        )) {
            Button("OK") {
                appState.errorMessage = nil
            }
        } message: {
            if let error = appState.errorMessage {
                Text(error)
            }
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        List {
            // Mounted volumes section
            Section("Mounted Volumes") {
                if appState.mountedVolumes.isEmpty {
                    Text("No volumes mounted")
                        .foregroundStyle(.secondary)
                        .italic()
                } else {
                    ForEach(appState.mountedVolumes) { volume in
                        MountedVolumeRow(volume: volume)
                    }
                }
            }

            // Saved servers section
            Section("Saved Servers") {
                if appState.savedServers.isEmpty {
                    Text("No saved servers")
                        .foregroundStyle(.secondary)
                        .italic()
                } else {
                    ForEach(appState.savedServers) { server in
                        SavedServerRow(server: server)
                    }
                    .onDelete(perform: deleteServers)
                }
            }
        }
        .navigationTitle("ClassicShare")
        .toolbar {
            ToolbarItem {
                Button(action: { appState.showConnectSheet = true }) {
                    Label("Connect", systemImage: "plus")
                }
            }
        }
    }

    private func deleteServers(at offsets: IndexSet) {
        for index in offsets {
            appState.removeSavedServer(appState.savedServers[index])
        }
    }
}

// MARK: - Detail View

struct DetailView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)

            Text("Connect to a Classic Mac")
                .font(.title2)
                .fontWeight(.medium)

            Text("Mount AFP shares from System 7, 8, or 9 Macs\nusing Personal File Sharing.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)

            Button(action: { appState.showConnectSheet = true }) {
                Label("Connect to Server", systemImage: "network")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            // Quick tip
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Finding your Mac's IP address", systemImage: "lightbulb")
                        .font(.headline)

                    Text("""
                    On your vintage Mac:
                    1. Open the TCP/IP control panel
                    2. Look for the IP Address field
                    3. Enter that address in ClassicShare
                    """)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                .padding(8)
            }
            .frame(maxWidth: 400)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(NSColor.windowBackgroundColor))
    }
}

// MARK: - Row Views

struct MountedVolumeRow: View {
    let volume: MountedVolume

    var body: some View {
        HStack {
            Image(systemName: "externaldrive.fill")
                .foregroundStyle(.blue)

            VStack(alignment: .leading) {
                Text(volume.name)
                    .fontWeight(.medium)
                Text(volume.serverHost)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if volume.isReadOnly {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }
        }
    }
}

struct SavedServerRow: View {
    @EnvironmentObject var appState: AppState
    let server: SavedServer

    var body: some View {
        HStack {
            Image(systemName: server.isFavorite ? "star.fill" : "desktopcomputer")
                .foregroundStyle(server.isFavorite ? .yellow : .secondary)

            VStack(alignment: .leading) {
                Text(server.displayString)
                    .fontWeight(.medium)
                if !server.isGuestLogin {
                    Text(server.username)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Guest")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            connectToServer(server)
        }
        .contextMenu {
            Button("Connect") {
                connectToServer(server)
            }
            Divider()
            Button(server.isFavorite ? "Remove from Favorites" : "Add to Favorites") {
                toggleFavorite(server)
            }
            Divider()
            Button("Remove", role: .destructive) {
                appState.removeSavedServer(server)
            }
        }
    }

    private func connectToServer(_ server: SavedServer) {
        // TODO: Implement connection
        appState.showConnectSheet = true
    }

    private func toggleFavorite(_ server: SavedServer) {
        if let index = appState.savedServers.firstIndex(where: { $0.id == server.id }) {
            appState.savedServers[index].isFavorite.toggle()
            appState.saveSavedServers()
        }
    }
}

#Preview {
    ContentView()
        .environmentObject(AppState())
}
