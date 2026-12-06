// ConnectView.swift
// AfterTalk
//
// Connection dialog for connecting to AFP servers

import AFPProtocol
import AppleTalkCore
@preconcurrency import FSKit
import Shared
import SwiftUI

struct ConnectView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) var dismiss

    @State private var serverAddress = ""
    @State private var port = "548"
    @State private var appleTalkInterface: String? = nil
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
            // Header - Platinum style
            HStack {
                Image(systemName: "desktopcomputer")
                    .font(.largeTitle)
                    .foregroundStyle(PlatinumColors.selection)
                VStack(alignment: .leading) {
                    Text("Connect to Server")
                        .font(PlatinumFonts.systemBold)
                        .foregroundColor(PlatinumColors.text)
                    Text("AFP File Sharing")
                        .font(PlatinumFonts.small)
                        .foregroundStyle(PlatinumColors.inactiveText)
                }
                Spacer()
            }
            .padding()
            .background(PlatinumColors.windowBackground)

            // Separator with 3D effect
            Rectangle()
                .fill(PlatinumColors.shadow)
                .frame(height: 1)
            Rectangle()
                .fill(PlatinumColors.highlight)
                .frame(height: 1)

            // Content based on stage
            switch connectionStage {
            case .enterAddress:
                addressFormView

            case .selectVolume:
                volumeSelectionView

            case .connecting:
                connectingView
            }

            // Separator with 3D effect
            Rectangle()
                .fill(PlatinumColors.shadow)
                .frame(height: 1)
            Rectangle()
                .fill(PlatinumColors.highlight)
                .frame(height: 1)

            // Buttons - Platinum style
            HStack {
                if connectionStage == .selectVolume {
                    Button("Back") {
                        connectionStage = .enterAddress
                    }
                    .buttonStyle(.platinum)
                }

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.platinum)
                .keyboardShortcut(.cancelAction)

                switch connectionStage {
                case .enterAddress:
                    Button("Connect") {
                        startConnection()
                    }
                    .buttonStyle(.platinumDefault)
                    .keyboardShortcut(.defaultAction)
                    .disabled(serverAddress.isEmpty || isConnecting)

                case .selectVolume:
                    Button("Mount") {
                        mountSelectedVolume()
                    }
                    .buttonStyle(.platinumDefault)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedVolume == nil || isConnecting)

                case .connecting:
                    Button("Connect") {}
                        .buttonStyle(.platinum)
                        .disabled(true)
                }
            }
            .padding()
            .background(PlatinumColors.windowBackground)
        }
        .background(PlatinumColors.windowBackground)
        .frame(width: 480)
        .onAppear {
            // Pre-populate from saved server if one was selected (fetch password from Keychain)
            if let server = appState.serverToConnect {
                serverAddress = server.host
                port = String(server.port)
                appleTalkInterface = server.appleTalkInterface
                username = server.username
                connectAsGuest = server.isGuestLogin
                if !server.isGuestLogin,
                   let stored = KeychainService.loadPassword(serverKey: server.keychainServerKey, username: server.username) {
                    password = stored
                    savePassword = true
                } else {
                    password = ""
                    savePassword = false
                }
                saveServer = false
            }
        }
        .onDisappear {
            // Clear the selected server when sheet closes
            appState.serverToConnect = nil
        }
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
                        .font(PlatinumFonts.system)
                        .foregroundColor(PlatinumColors.text)
                        .gridColumnAlignment(.trailing)
                    TextField("IP address or hostname", text: $serverAddress)
                        .textFieldStyle(.platinum)
                }

                GridRow {
                    Text("Port:")
                        .font(PlatinumFonts.system)
                        .foregroundColor(PlatinumColors.text)
                    HStack {
                        TextField("548", text: $port)
                            .textFieldStyle(.platinum)
                            .frame(width: 80)
                        Spacer()
                    }
                }
            }

            // 3D separator
            VStack(spacing: 0) {
                Rectangle().fill(PlatinumColors.shadow).frame(height: 1)
                Rectangle().fill(PlatinumColors.highlight).frame(height: 1)
            }
            .padding(.vertical, 4)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("")
                        .gridColumnAlignment(.trailing)
                    Toggle("Connect as Guest", isOn: $connectAsGuest)
                        .toggleStyle(.platinum)
                }

                if !connectAsGuest {
                    GridRow {
                        Text("Username:")
                            .font(PlatinumFonts.system)
                            .foregroundColor(PlatinumColors.text)
                        TextField("", text: $username)
                            .textFieldStyle(.platinum)
                    }

                    GridRow {
                        Text("Password:")
                            .font(PlatinumFonts.system)
                            .foregroundColor(PlatinumColors.text)
                        PlatinumSecureField(title: "", text: $password)
                    }

                    GridRow {
                        Text("")
                        Toggle("Save password in Keychain", isOn: $savePassword)
                            .toggleStyle(.platinum)
                    }
                }
            }

            // Only show "Save this server" for new connections
            if appState.serverToConnect == nil {
                VStack(spacing: 0) {
                    Rectangle().fill(PlatinumColors.shadow).frame(height: 1)
                    Rectangle().fill(PlatinumColors.highlight).frame(height: 1)
                }
                .padding(.vertical, 4)

                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text("")
                            .gridColumnAlignment(.trailing)
                        Toggle("Save this server", isOn: $saveServer)
                            .toggleStyle(.platinum)
                    }
                }
            }

            if let error = connectionError {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(error)
                        .foregroundStyle(.red)
                        .font(PlatinumFonts.system)
                }
            }
        }
        .padding()
        .background(PlatinumColors.windowBackground)
    }

    // MARK: - Volume Selection

    private var volumeSelectionView: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let info = serverInfo {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Connected to \(info.serverName)")
                        .font(PlatinumFonts.systemBold)
                        .foregroundColor(PlatinumColors.text)
                }

                Text("Select a volume to mount:")
                    .font(PlatinumFonts.system)
                    .foregroundStyle(PlatinumColors.inactiveText)

                // Platinum-style list with 3D inset border
                ZStack {
                    // Inset background
                    Rectangle()
                        .fill(Color.white)
                    PlatinumTextFieldBackground()

                    List(availableVolumes, id: \.self, selection: $selectedVolume) { volume in
                        HStack {
                            Image(systemName: "externaldrive.fill")
                                .foregroundStyle(PlatinumColors.selection)
                            Text(volume)
                                .font(PlatinumFonts.system)
                                .foregroundColor(PlatinumColors.text)
                        }
                        .tag(volume)
                        .listRowBackground(Color.clear)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
                .frame(height: 150)
            }
        }
        .padding()
        .background(PlatinumColors.windowBackground)
    }

    // MARK: - Connecting

    private var connectingView: some View {
        VStack(spacing: 16) {
            ProgressView()
                .scaleEffect(1.5)

            Text("Connecting to \(serverAddress)...")
                .font(PlatinumFonts.system)
                .foregroundStyle(PlatinumColors.inactiveText)
        }
        .frame(height: 150)
        .frame(maxWidth: .infinity)
        .padding()
        .background(PlatinumColors.windowBackground)
    }

    // MARK: - Actions

    private func startConnection() {
        guard !serverAddress.isEmpty else { return }

        isConnecting = true
        connectionError = nil
        connectionStage = .connecting

        let hostValue = serverAddress
        let portNum = UInt16(port) ?? 548
        let iface = appleTalkInterface
        let isGuest = connectAsGuest
        let userValue = username
        let passValue = password
        let shouldSaveServer = saveServer
        let shouldSavePassword = savePassword

        Task {
            do {
                let client: AFPClient
                let keychainKey: String
                if let iface = iface {
                    let address = try AppleTalkAddressParser.parse(hostValue)
                    let xpcNet = XPCNetworkTransport(.etherTalk(interface: iface))
                    let transport = XPCTransport(
                        xpcTransport: xpcNet,
                        serverNet: address.network,
                        serverNode: address.node,
                        serverSocket: address.socket
                    )
                    client = AFPClient(transport: transport)
                    keychainKey = "\(address.network).\(address.node).\(address.socket)"
                } else {
                    client = AFPClient(host: hostValue, port: portNum)
                    keychainKey = "\(hostValue):\(portNum)"
                }

                try await client.connect()
                do {
                    if isGuest {
                        try await client.loginGuest()
                    } else {
                        try await client.login(username: userValue, password: passValue)
                    }

                    let volumes = try await client.getVolumes()
                    let clientServerName = await client.serverName
                    let clientMachineType = await client.machineType
                    await client.disconnect()

                    // Honor "Save password in Keychain" toggle strictly
                    if !isGuest && !userValue.isEmpty {
                        if shouldSavePassword {
                            KeychainService.savePassword(passValue, serverKey: keychainKey, username: userValue)
                        } else {
                            KeychainService.deletePassword(serverKey: keychainKey, username: userValue)
                        }
                    }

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

                        if shouldSaveServer {
                            let server = SavedServer(
                                host: hostValue,
                                port: portNum,
                                username: isGuest ? "" : userValue,
                                appleTalkInterface: iface,
                                displayName: clientServerName
                            )
                            appState.addSavedServer(server)
                        }
                    }
                } catch {
                    await client.disconnect()
                    throw error
                }
            } catch {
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

        let hostValue = serverAddress
        let portNum = UInt16(port) ?? 548
        let iface = appleTalkInterface
        let isGuest = connectAsGuest
        let userValue = username
        let passValue = password
        let keepPasswordInKeychain = savePassword

        Task {
            do {
                var urlComponents = URLComponents()
                let keychainKey: String

                if let iface = iface {
                    let address = try AppleTalkAddressParser.parse(hostValue)
                    let addrStr = "\(address.network).\(address.node).\(address.socket)"
                    urlComponents.scheme = "aft+at"
                    urlComponents.host = iface
                    urlComponents.path = "/\(addrStr)/\(volumeName)"
                    keychainKey = addrStr
                } else {
                    urlComponents.scheme = "aft"
                    urlComponents.host = hostValue
                    if portNum != 548 {
                        urlComponents.port = Int(portNum)
                    }
                    urlComponents.path = "/\(volumeName)"
                    keychainKey = "\(hostValue):\(portNum)"
                }

                if !isGuest && !userValue.isEmpty {
                    urlComponents.user = userValue
                    // Store password in Keychain so AfterTalkFS retrieves it securely without exposing it in Process.arguments
                    if !passValue.isEmpty {
                        KeychainService.savePassword(passValue, serverKey: keychainKey, username: userValue)
                    }
                }

                guard let aftURL = urlComponents.url else {
                    throw MountError.invalidURL
                }

                let mounted: Bool
                do {
                    mounted = try await mountViaFSKitURL(aftURL, volumeName: volumeName)
                } catch {
                    if !isGuest && !keepPasswordInKeychain {
                        KeychainService.deletePassword(serverKey: keychainKey, username: userValue)
                    }
                    throw error
                }

                if !isGuest && !keepPasswordInKeychain {
                    // Remove ephemeral credential once mount handshake has completed
                    KeychainService.deletePassword(serverKey: keychainKey, username: userValue)
                }

                if mounted {
                    await MainActor.run {
                        dismiss()
                    }
                } else {
                    throw MountError.mountFailed("FSKit extension not registered for \(aftURL.scheme ?? "aft"):// scheme.")
                }
            } catch {
                await MainActor.run {
                    connectionError = error.localizedDescription
                    isConnecting = false
                    connectionStage = .selectVolume
                }
            }
        }
    }

    /// Sanitize volume name for mount directory creation (prevents path traversal)
    private func sanitizedMountDirectoryName(_ raw: String) -> String {
        let filtered = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if filtered.isEmpty || filtered == "." || filtered == ".." {
            return "AFPVolume"
        }
        return filtered
    }

    /// Mount via FSKit using /sbin/mount asynchronously off the main thread in a private 0700 directory
    private func mountViaFSKitURL(_ mountURL: URL, volumeName: String) async throws -> Bool {
        let safeName = sanitizedMountDirectoryName(volumeName)
        let mountsRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AfterTalk/Mounts", isDirectory: true)

        try FileManager.default.createDirectory(
            at: mountsRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let mountPointURL = mountsRoot.appendingPathComponent("\(safeName)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: mountPointURL,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )

        let (status, errorOutput) = try await runMountProcess(url: mountURL, mountPoint: mountPointURL.path)

        if status == 0 {
            await MainActor.run {
                appState.refreshMountedVolumes()
            }
            return true
        } else {
            try? FileManager.default.removeItem(at: mountPointURL)
            throw MountError.mountFailed(errorOutput.isEmpty ? "Unknown error (exit \(status))" : errorOutput)
        }
    }

    private func runMountProcess(url: URL, mountPoint: String) async throws -> (Int32, String) {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(filePath: "/sbin/mount")
            process.arguments = ["-F", "-t", "aft", url.absoluteString, mountPoint]

            let errorPipe = Pipe()
            process.standardError = errorPipe

            process.terminationHandler = { proc in
                let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
                let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                continuation.resume(returning: (proc.terminationStatus, msg))
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    enum MountError: LocalizedError {
        case invalidURL
        case mountFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidURL:
                return "Invalid mount URL"
            case .mountFailed(let message):
                return "Mount failed: \(message)"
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
