// ContentView.swift
// AfterTalk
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
            PlatinumSidebar(width: sidebarWidth, discoveryService: appState.discoveryService)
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
    @ObservedObject var discoveryService: AppleTalkDiscoveryService
    let width: CGFloat

    init(width: CGFloat, discoveryService: AppleTalkDiscoveryService) {
        self.width = width
        self.discoveryService = discoveryService
    }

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

                // Discovered Servers section (AppleTalk)
                DiscoveredServersSection(discoveryService: discoveryService)
                    .environmentObject(appState)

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
    @State private var dragStartPosition: CGFloat? = nil
    @State private var isHovering = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(PlatinumColors.windowBackground)
                .frame(width: 6)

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
            if hovering && !isHovering {
                isHovering = true
                NSCursor.resizeLeftRight.push()
            } else if !hovering && isHovering {
                isHovering = false
                NSCursor.pop()
            }
        }
        .onDisappear {
            if isHovering {
                isHovering = false
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture()
                .onChanged { value in
                    if dragStartPosition == nil {
                        dragStartPosition = position
                    }
                    let base = dragStartPosition ?? position
                    position = max(150, min(400, base + value.translation.width))
                }
                .onEnded { _ in
                    dragStartPosition = nil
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
                    3. Enter that address in AfterTalk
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

// MARK: - Discovered Servers Section

struct DiscoveredServersSection: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var discoveryService: AppleTalkDiscoveryService
    @State private var isExpanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Section header with interface picker and toggle
            HStack {
                Text("AppleTalk")
                    .font(PlatinumFonts.systemBold)
                    .foregroundColor(PlatinumColors.text)

                Spacer()

                // Interface picker
                if !discoveryService.availableInterfaces.isEmpty {
                    Picker("", selection: $discoveryService.selectedInterface) {
                        ForEach(discoveryService.availableInterfaces) { iface in
                            Text(iface.name).tag(iface.name as String?)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 90)
                    .font(PlatinumFonts.small)
                }

                // Discovery toggle button
                Button {
                    Task {
                        await discoveryService.toggleDiscovery()
                    }
                } label: {
                    if discoveryService.isDiscovering {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 10))
                    } else {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.system(size: 10))
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(discoveryService.isDiscovering ? PlatinumColors.selection : PlatinumColors.inactiveText)
                .help(discoveryService.isDiscovering ? "Stop discovery" : "Start discovery")
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)

            // Server list
            VStack(alignment: .leading, spacing: 0) {
                if discoveryService.availableInterfaces.isEmpty {
                    PlatinumEmptyRow(text: "No interfaces")
                } else if !discoveryService.isDiscovering {
                    PlatinumEmptyRow(text: "Click antenna to scan")
                } else if discoveryService.discoveredServers.isEmpty {
                    HStack(spacing: 6) {
                        ProgressView()
                            .scaleEffect(0.6)
                        Text("Scanning...")
                            .font(PlatinumFonts.system)
                            .foregroundStyle(PlatinumColors.inactiveText)
                            .italic()
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                } else {
                    ForEach(discoveryService.discoveredServers) { server in
                        DiscoveredServerRow(server: server)
                            .environmentObject(appState)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white)
            .overlay(PlatinumInsetBorder())
            .padding(.bottom, 8)

            // Error message
            if let error = discoveryService.errorMessage {
                Text(error)
                    .font(PlatinumFonts.small)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
                    .padding(.bottom, 4)
            }
        }
    }
}

// MARK: - Discovered Server Row

struct DiscoveredServerRow: View {
    @EnvironmentObject var appState: AppState
    let server: DiscoveredServer
    @State private var isSelected = false

    var body: some View {
        HStack(spacing: 6) {
            // AppleTalk icon with availability indicator
            ZStack {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 12))
                    .foregroundStyle(isSelected ? .white : (server.isUnavailable ? PlatinumColors.inactiveText : PlatinumColors.text))

                if server.hasTCPAddress {
                    // Small TCP indicator
                    Circle()
                        .fill(Color.green)
                        .frame(width: 6, height: 6)
                        .offset(x: 6, y: -6)
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text(server.displayName)
                        .font(PlatinumFonts.system)
                        .foregroundColor(isSelected ? .white : (server.isUnavailable ? PlatinumColors.inactiveText : PlatinumColors.text))

                    if server.isUnavailable {
                        Text("(offline)")
                            .font(PlatinumFonts.small)
                            .foregroundStyle(isSelected ? .white.opacity(0.6) : PlatinumColors.inactiveText)
                    }
                }

                // Show address info
                Text(server.hasTCPAddress ? server.tcpAddresses.first! : server.addressString)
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
            connectToServer()
        }
        .contextMenu {
            Button("Connect") {
                connectToServer()
            }

            if server.hasTCPAddress {
                Button("Connect via TCP/IP") {
                    connectViaTCP()
                }
            }

            Button("Connect via AppleTalk") {
                connectViaAppleTalk()
            }
        }
    }

    private func connectToServer() {
        // Prefer TCP if available
        if server.hasTCPAddress {
            connectViaTCP()
        } else {
            connectViaAppleTalk()
        }
    }

    private func connectViaTCP() {
        guard let address = server.tcpAddresses.first else { return }

        // Parse host:port if present
        let parts = address.split(separator: ":")
        let host = String(parts[0])
        let port = parts.count > 1 ? UInt16(parts[1]) ?? 548 : 548

        let savedServer = SavedServer(
            host: host,
            port: port,
            displayName: server.displayName
        )
        appState.serverToConnect = savedServer
        appState.showConnectSheet = true
    }

    private func connectViaAppleTalk() {
        let iface = appState.discoveryService.selectedInterface ?? "en0"
        let savedServer = SavedServer(
            host: server.addressString,
            port: 0,
            appleTalkInterface: iface,
            displayName: "\(server.displayName) (AppleTalk)"
        )
        appState.serverToConnect = savedServer
        appState.showConnectSheet = true
    }
}

#Preview {
    ContentView()
        .environmentObject(AppState())
        .frame(width: 700, height: 500)
}
