// ConnectView.swift
// ClassicShare
//
// Connection dialog for connecting to AFP servers

import AFPProtocol
@preconcurrency import FSKit
import NetFS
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
            // Pre-populate from saved server if one was selected
            if let server = appState.serverToConnect {
                serverAddress = server.host
                port = String(server.port)
                username = server.username
                password = server.password
                connectAsGuest = server.isGuestLogin
                saveServer = false  // Already saved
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
                        password: connectAsGuest ? "" : password,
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
                // Build CSAFP URL (custom scheme for our FSKit extension)
                let portNum = UInt16(port) ?? 548
                var urlComponents = URLComponents()
                urlComponents.scheme = "csafp"  // Our custom scheme registered with FSKit
                urlComponents.host = serverAddress
                if portNum != 548 {
                    urlComponents.port = Int(portNum)
                }
                if !connectAsGuest && !username.isEmpty {
                    urlComponents.user = username
                }
                urlComponents.path = "/\(volumeName)"

                guard let csafpURL = urlComponents.url else {
                    throw NSError(
                        domain: "ClassicShare", code: 1,
                        userInfo: [
                            NSLocalizedDescriptionKey: "Invalid server URL"
                        ])
                }

                // Try FSKit mount via URL opening
                // This should trigger our FSKit extension if properly registered
                let mounted = try await mountViaFSKitURL(csafpURL, password: password)

                if mounted {
                    // FSKit mount succeeded - volume should appear in Finder
                    await MainActor.run {
                        dismiss()
                    }
                } else {
                    // FSKit not available - show error with registration help
                    throw NSError(
                        domain: "ClassicShare",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey: """
                                FSKit extension not registered for csafp:// scheme.

                                Try:
                                1. Quit and relaunch the app
                                2. Check System Settings > Privacy & Security > Extensions
                                3. Run: pluginkit -m -v | grep classicshare
                                """
                        ]
                    )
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

    /// Mount via FSKit using the mount command
    /// Returns true on success, throws on failure
    private func mountViaFSKitURL(_ url: URL, password: String) async throws -> Bool {
        // Build URL with credentials for mount command
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if !password.isEmpty {
            components.password = password
        }
        guard let mountURL = components.url else {
            throw MountError.invalidURL
        }

        // Create mount point using volume name
        let volumeName = url.lastPathComponent.isEmpty ? "AFPVolume" : url.lastPathComponent
        let mountPoint = "/tmp/classicshare-\(volumeName)"

        // Ensure mount point directory exists
        try FileManager.default.createDirectory(
            atPath: mountPoint,
            withIntermediateDirectories: true
        )

        // Run: mount -F -t csafp <url> <mountpoint>
        let process = Process()
        process.executableURL = URL(filePath: "/sbin/mount")
        process.arguments = ["-F", "-t", "csafp", mountURL.absoluteString, mountPoint]

        let errorPipe = Pipe()
        process.standardError = errorPipe

        try process.run()
        process.waitUntilExit()

        if process.terminationStatus == 0 {
            // Refresh mounted volumes list
            await MainActor.run {
                appState.refreshMountedVolumes()
            }
            return true
        } else {
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let errorMessage = String(data: errorData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Unknown error"
            throw MountError.mountFailed(errorMessage)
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

    /// Mount a volume using NetFS framework
    /// This is the standard macOS API for mounting network volumes
    /// Returns the mount point URL on success
    private func mountViaFSKit(url: URL, volumeName: String, password: String) async throws -> URL {
        // Use NetFSMountURLSync - the standard macOS network mount API
        // This will route to the appropriate filesystem handler (including FSKit extensions)

        var mountPoints: Unmanaged<CFArray>?

        // Build open options
        let openOptions = NSMutableDictionary()
        if connectAsGuest {
            openOptions[kNetFSUseGuestKey] = true
        }

        // Build mount options
        let mountOptions = NSMutableDictionary()
        // kNetFSSoftMountKey defaults to true if not set

        // Call NetFSMountURLSync
        let result = NetFSMountURLSync(
            url as CFURL,
            nil,  // Use default mount path (system will choose /Volumes/volumeName)
            connectAsGuest ? nil : username as CFString?,
            password.isEmpty ? nil : password as CFString,
            openOptions,
            mountOptions,
            &mountPoints
        )

        if result != 0 {
            // Convert error code to description
            let errorDescription: String
            switch result {
            case ENETFSPWDNEEDSCHANGE:
                errorDescription = "Password needs to be changed"
            case ENETFSPWDPOLICY:
                errorDescription = "Password policy violation"
            case ENETFSACCOUNTRESTRICTED:
                errorDescription = "Account is restricted"
            case ENETFSNOSHARESAVAIL:
                errorDescription = "No shares available"
            case ENETFSNOAUTHMECHSUPP:
                errorDescription = "No supported authentication mechanism"
            case ENETFSNOPROTOVERSSUPP:
                errorDescription = "No supported protocol version"
            case Int32(ENOENT):
                errorDescription = "Mount point not found"
            case Int32(EACCES):
                errorDescription = "Access denied"
            case Int32(ETIMEDOUT):
                errorDescription = "Connection timed out"
            default:
                if result > 0 {
                    // Positive = errno
                    errorDescription = String(cString: strerror(result))
                } else {
                    // Negative = OSStatus
                    errorDescription = "Error code: \(result)"
                }
            }

            throw NSError(
                domain: "NetFS",
                code: Int(result),
                userInfo: [NSLocalizedDescriptionKey: "Mount failed: \(errorDescription)"]
            )
        }

        // Get the mount path from the result
        guard let mountPointsArray = mountPoints?.takeRetainedValue() as? [String],
              let mountPath = mountPointsArray.first else {
            throw NSError(
                domain: "ClassicShare",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Mount succeeded but no mount point returned"]
            )
        }

        return URL(filePath: mountPath)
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
