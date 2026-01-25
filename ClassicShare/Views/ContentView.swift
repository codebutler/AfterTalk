// ContentView.swift
// ClassicShare
//
// Main window content - Custom Platinum UI

import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @State private var sidebarWidth: CGFloat = 200

    var body: some View {
        HStack(spacing: 0) {
            // Custom sidebar
            PlatinumSidebar(width: sidebarWidth)
                .environmentObject(appState)

            // Resizable divider
            PlatinumDivider(position: $sidebarWidth)

            // Detail area
            DetailView()
                .environmentObject(appState)
        }
        .background(PlatinumColors.windowBackground)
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

// MARK: - Platinum Sidebar

struct PlatinumSidebar: View {
    @EnvironmentObject var appState: AppState
    let width: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            // Sidebar content with inset list
            VStack(spacing: 0) {
                // Mounted Volumes section
                PlatinumSidebarSection(title: "Mounted Volumes") {
                    if appState.mountedVolumes.isEmpty {
                        PlatinumEmptyRow(text: "No volumes mounted")
                    } else {
                        ForEach(appState.mountedVolumes) { volume in
                            MountedVolumeRow(volume: volume)
                        }
                    }
                }

                // Saved Servers section
                PlatinumSidebarSection(title: "Saved Servers") {
                    if appState.savedServers.isEmpty {
                        PlatinumEmptyRow(text: "No saved servers")
                    } else {
                        ForEach(appState.savedServers) { server in
                            SavedServerRow(server: server)
                                .environmentObject(appState)
                        }
                    }
                }

                Spacer()
            }
            .padding(8)

            // Extension status bar at bottom
            ExtensionStatusView()
                .environmentObject(appState)
        }
        .frame(width: width)
        .background(PlatinumColors.windowBackground)
    }
}

// MARK: - Sidebar Section

struct PlatinumSidebarSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Section header
            Text(title)
                .font(PlatinumFonts.systemBold)
                .foregroundColor(PlatinumColors.text)
                .padding(.horizontal, 4)
                .padding(.vertical, 4)

            // Inset list area with 3D border
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white)
            .overlay(
                PlatinumInsetBorder()
            )
            .padding(.bottom, 8)
        }
    }
}

// MARK: - Inset Border (3D effect for list areas)

struct PlatinumInsetBorder: View {
    var body: some View {
        GeometryReader { geometry in
            let w = geometry.size.width
            let h = geometry.size.height

            ZStack {
                // Outer black border
                Rectangle()
                    .stroke(Color.black, lineWidth: 1)

                // Top and left shadow (dark)
                Path { path in
                    path.move(to: CGPoint(x: 1, y: h - 1))
                    path.addLine(to: CGPoint(x: 1, y: 1))
                    path.addLine(to: CGPoint(x: w - 1, y: 1))
                }
                .stroke(PlatinumColors.shadow, lineWidth: 1)

                // Bottom and right highlight (light)
                Path { path in
                    path.move(to: CGPoint(x: 1, y: h - 1))
                    path.addLine(to: CGPoint(x: w - 1, y: h - 1))
                    path.addLine(to: CGPoint(x: w - 1, y: 1))
                }
                .stroke(PlatinumColors.highlight, lineWidth: 1)
            }
        }
    }
}

// MARK: - Empty Row

struct PlatinumEmptyRow: View {
    let text: String

    var body: some View {
        Text(text)
            .font(PlatinumFonts.system)
            .foregroundStyle(PlatinumColors.inactiveText)
            .italic()
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
    }
}

// MARK: - Draggable Divider

struct PlatinumDivider: View {
    @Binding var position: CGFloat
    @State private var isDragging = false

    var body: some View {
        ZStack {
            // Background
            Rectangle()
                .fill(PlatinumColors.windowBackground)
                .frame(width: 6)

            // 3D groove effect
            HStack(spacing: 0) {
                Rectangle()
                    .fill(PlatinumColors.shadow)
                    .frame(width: 1)
                Rectangle()
                    .fill(PlatinumColors.highlight)
                    .frame(width: 1)
            }
        }
        .frame(width: 6)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture()
                .onChanged { value in
                    let newWidth = position + value.translation.width
                    position = max(150, min(400, newWidth))
                }
        )
    }
}

// MARK: - Extension Status View

struct ExtensionStatusView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color(appState.extensionStatus.statusColor))
                .frame(width: 8, height: 8)

            Text("FSKit: \(appState.extensionStatus.statusText)")
                .font(PlatinumFonts.small)
                .foregroundStyle(PlatinumColors.inactiveText)
                .lineLimit(1)

            Spacer()

            if !appState.extensionStatus.isWorking {
                Button("Fix") {
                    openExtensionSettings()
                }
                .font(PlatinumFonts.small)
                .buttonStyle(.platinum)
            }

            Button {
                Task {
                    await appState.refreshExtensionStatus()
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(PlatinumColors.inactiveText)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(PlatinumColors.buttonFace)
        .overlay(
            Rectangle()
                .fill(PlatinumColors.shadow)
                .frame(height: 1),
            alignment: .top
        )
    }

    private func openExtensionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Detail View

struct DetailView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "desktopcomputer")
                .font(.system(size: 64))
                .foregroundStyle(PlatinumColors.inactiveText)

            Text("Connect to a Classic Mac")
                .font(PlatinumFonts.systemBold)
                .foregroundColor(PlatinumColors.text)

            Text("Mount AFP shares from System 7, 8, or 9 Macs\nusing Personal File Sharing.")
                .font(PlatinumFonts.system)
                .multilineTextAlignment(.center)
                .foregroundStyle(PlatinumColors.inactiveText)

            Button(action: { appState.showConnectSheet = true }) {
                Label("Connect to Server", systemImage: "network")
            }
            .buttonStyle(.platinumDefault)

            // Quick tip box
            PlatinumGroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "lightbulb")
                        Text("Finding your Mac's IP address")
                            .font(PlatinumFonts.systemBold)
                    }
                    .foregroundColor(PlatinumColors.text)

                    Text("""
                    On your vintage Mac:
                    1. Open the TCP/IP control panel
                    2. Look for the IP Address field
                    3. Enter that address in ClassicShare
                    """)
                    .font(PlatinumFonts.system)
                    .foregroundStyle(PlatinumColors.inactiveText)
                }
            }
            .frame(maxWidth: 350)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PlatinumColors.windowBackground)
    }
}

// MARK: - Platinum Group Box

struct PlatinumGroupBox<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(12)
            .background(PlatinumColors.buttonFace)
            .overlay(
                PlatinumRaisedBorder()
            )
    }
}

struct PlatinumRaisedBorder: View {
    var body: some View {
        GeometryReader { geometry in
            let w = geometry.size.width
            let h = geometry.size.height

            ZStack {
                // Outer black border
                Rectangle()
                    .stroke(Color.black, lineWidth: 1)

                // Top and left highlight (light)
                Path { path in
                    path.move(to: CGPoint(x: 1, y: h - 1))
                    path.addLine(to: CGPoint(x: 1, y: 1))
                    path.addLine(to: CGPoint(x: w - 1, y: 1))
                }
                .stroke(PlatinumColors.highlight, lineWidth: 1)

                // Bottom and right shadow (dark)
                Path { path in
                    path.move(to: CGPoint(x: 1, y: h - 1))
                    path.addLine(to: CGPoint(x: w - 1, y: h - 1))
                    path.addLine(to: CGPoint(x: w - 1, y: 1))
                }
                .stroke(PlatinumColors.shadow, lineWidth: 1)
            }
        }
    }
}

// MARK: - Row Views

struct MountedVolumeRow: View {
    let volume: MountedVolume
    @State private var isSelected = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "externaldrive.fill")
                .font(.system(size: 12))
                .foregroundStyle(isSelected ? .white : PlatinumColors.selection)

            VStack(alignment: .leading, spacing: 0) {
                Text(volume.name)
                    .font(PlatinumFonts.system)
                    .foregroundColor(isSelected ? .white : PlatinumColors.text)
                Text(volume.serverHost)
                    .font(PlatinumFonts.small)
                    .foregroundStyle(isSelected ? .white.opacity(0.8) : PlatinumColors.inactiveText)
            }

            Spacer()

            if volume.isReadOnly {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(isSelected ? .white.opacity(0.8) : PlatinumColors.inactiveText)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(isSelected ? PlatinumColors.selection : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            isSelected = true
        }
    }
}

struct SavedServerRow: View {
    @EnvironmentObject var appState: AppState
    let server: SavedServer
    @State private var isSelected = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: server.isFavorite ? "star.fill" : "desktopcomputer")
                .font(.system(size: 12))
                .foregroundStyle(server.isFavorite ? .yellow : (isSelected ? .white : PlatinumColors.inactiveText))

            VStack(alignment: .leading, spacing: 0) {
                Text(server.displayString)
                    .font(PlatinumFonts.system)
                    .foregroundColor(isSelected ? .white : PlatinumColors.text)
                Text(server.isGuestLogin ? "Guest" : server.username)
                    .font(PlatinumFonts.small)
                    .foregroundStyle(isSelected ? .white.opacity(0.8) : PlatinumColors.inactiveText)
            }

            Spacer()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(isSelected ? PlatinumColors.selection : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            isSelected = true
        }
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
        appState.serverToConnect = server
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
        .frame(width: 700, height: 500)
}
