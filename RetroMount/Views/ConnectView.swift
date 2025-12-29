// ConnectView.swift
// RetroMount
//
// Connection dialog for connecting to AFP servers

import AFPProtocol
import SwiftUI

struct ConnectView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) var dismiss

    @State private var serverAddress = ""
    @State private var port = "548"
    @State private var username = ""
    @State private var password = ""
    @State private var connectAsGuest = true
    @State private var savePassword = false
    @State private var saveServer = true

    @State private var isConnecting = false
    @State private var connectionError: String?
    @State private var serverInfo: ServerConnectionInfo?
    @State private var availableVolumes: [String] = []
    @State private var selectedVolume: String?

    @State private var connectionStage: ConnectionStage = .enterAddress

    enum ConnectionStage {
        case enterAddress
        case selectVolume
        case connecting
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "desktopcomputer")
                    .font(.largeTitle)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading) {
                    Text("Connect to Server")
                        .font(.headline)
                    Text("AFP File Sharing")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            // Content based on stage
            switch connectionStage {
            case .enterAddress:
                addressFormView

            case .selectVolume:
                volumeSelectionView

            case .connecting:
                connectingView
            }

            Divider()

            // Buttons
            HStack {
                if connectionStage == .selectVolume {
                    Button("Back") {
                        connectionStage = .enterAddress
                    }
                }

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                switch connectionStage {
                case .enterAddress:
                    Button("Connect") {
                        startConnection()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(serverAddress.isEmpty || isConnecting)

                case .selectVolume:
                    Button("Mount") {
                        mountSelectedVolume()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedVolume == nil || isConnecting)

                case .connecting:
                    Button("Connect") {}
                        .disabled(true)
                }
            }
            .padding()
        }
        .frame(width: 480)
        .alert(
            "Connection Error",
            isPresented: Binding(
                get: { connectionError != nil },
                set: { if !$0 { connectionError = nil } }
            )
        ) {
            Button("OK") { connectionError = nil }
        } message: {
            if let error = connectionError {
                Text(error)
            }
        }
    }

    // MARK: - Address Form

    private var addressFormView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Server Address:")
                        .gridColumnAlignment(.trailing)
                    TextField("IP address or hostname", text: $serverAddress)
                        .textFieldStyle(.roundedBorder)
                }

                GridRow {
                    Text("Port:")
                    HStack {
                        TextField("548", text: $port)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                        Spacer()
                    }
                }
            }

            Divider()
                .padding(.vertical, 4)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("")
                        .gridColumnAlignment(.trailing)
                    Toggle("Connect as Guest", isOn: $connectAsGuest)
                }

                if !connectAsGuest {
                    GridRow {
                        Text("Username:")
                        TextField("", text: $username)
                            .textFieldStyle(.roundedBorder)
                    }

                    GridRow {
                        Text("Password:")
                        SecureField("", text: $password)
                            .textFieldStyle(.roundedBorder)
                    }

                    GridRow {
                        Text("")
                        Toggle("Save password in Keychain", isOn: $savePassword)
                    }
                }
            }

            Divider()
                .padding(.vertical, 4)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("")
                        .gridColumnAlignment(.trailing)
                    Toggle("Save this server", isOn: $saveServer)
                }
            }

            if let error = connectionError {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(error)
                        .foregroundStyle(.red)
                        .font(.callout)
                }
            }
        }
        .padding()
    }

    // MARK: - Volume Selection

    private var volumeSelectionView: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let info = serverInfo {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Connected to \(info.serverName)")
                        .fontWeight(.medium)
                }

                Text("Select a volume to mount:")
                    .foregroundStyle(.secondary)

                List(availableVolumes, id: \.self, selection: $selectedVolume) { volume in
                    HStack {
                        Image(systemName: "externaldrive.fill")
                            .foregroundStyle(.blue)
                        Text(volume)
                    }
                    .tag(volume)
                }
                .listStyle(.bordered)
                .frame(height: 150)
            }
        }
        .padding()
    }

    // MARK: - Connecting

    private var connectingView: some View {
        VStack(spacing: 16) {
            ProgressView()
                .scaleEffect(1.5)

            Text("Connecting to \(serverAddress)...")
                .foregroundStyle(.secondary)
        }
        .frame(height: 150)
        .padding()
    }

    // MARK: - Actions

    private func startConnection() {
        guard !serverAddress.isEmpty else { return }

        isConnecting = true
        connectionError = nil
        connectionStage = .connecting

        Task {
            do {
                // Parse port
                let portNum = UInt16(port) ?? 548

                // Create client and connect
                let client = AFPClient(host: serverAddress, port: portNum)
                try await client.connect()

                // Authenticate
                if connectAsGuest {
                    try await client.loginGuest()
                } else {
                    try await client.login(username: username, password: password)
                }

                // Get available volumes
                let volumes = try await client.getVolumes()

                // Extract actor-isolated properties before MainActor.run
                let clientServerName = await client.serverName
                let clientMachineType = await client.machineType

                await MainActor.run {
                    serverInfo = ServerConnectionInfo(
                        serverName: clientServerName,
                        machineType: clientMachineType
                    )
                    availableVolumes = volumes.map { $0.name }

                    if availableVolumes.count == 1 {
                        selectedVolume = availableVolumes.first
                    }

                    isConnecting = false
                    connectionStage = .selectVolume
                }

                // Save server if requested
                if saveServer {
                    let server = SavedServer(
                        host: serverAddress,
                        port: portNum,
                        username: connectAsGuest ? "" : username,
                        displayName: clientServerName
                    )
                    await MainActor.run {
                        appState.addSavedServer(server)
                    }
                }

                // Disconnect for now - we'll reconnect when mounting
                await client.disconnect()

            } catch {
                print("Connection error: \(error)")
                await MainActor.run {
                    connectionError = error.localizedDescription
                    isConnecting = false
                    connectionStage = .enterAddress
                }
            }
        }
    }

    private func mountSelectedVolume() {
        guard let volumeName = selectedVolume else { return }

        isConnecting = true
        connectionStage = .connecting

        Task {
            do {
                // Build AFP URL
                let portNum = UInt16(port) ?? 548
                var urlComponents = URLComponents()
                urlComponents.scheme = "afp"
                urlComponents.host = serverAddress
                if portNum != 548 {
                    urlComponents.port = Int(portNum)
                }
                if !connectAsGuest && !username.isEmpty {
                    urlComponents.user = username
                }
                urlComponents.path = "/\(volumeName)"

                guard let url = urlComponents.url else {
                    throw NSError(
                        domain: "RetroMount", code: 1,
                        userInfo: [
                            NSLocalizedDescriptionKey: "Invalid server URL"
                        ])
                }

                // TODO: Use FSKit to mount the volume
                // For now, just add to mounted volumes list
                let mountedVolume = MountedVolume(
                    name: volumeName,
                    serverHost: serverAddress,
                    serverPort: portNum,
                    mountPoint: nil,
                    isReadOnly: false,
                    hasPassword: false,
                    totalBytes: 0,
                    freeBytes: 0,
                    mountedAt: Date()
                )

                await MainActor.run {
                    appState.mountedVolumes.append(mountedVolume)
                    dismiss()
                }

            } catch {
                print("Mount error: \(error)")
                await MainActor.run {
                    connectionError = error.localizedDescription
                    isConnecting = false
                    connectionStage = .selectVolume
                }
            }
        }
    }
}

// MARK: - Supporting Types

struct ServerConnectionInfo {
    let serverName: String
    let machineType: String
}

#Preview {
    ConnectView()
        .environmentObject(AppState())
}
