// AppState.swift
// AfterTalkGUI
//
// Global application state

import Foundation
import SwiftImGui
import AFPProtocol
import AppleTalkCore
import Shared

/// Which screen the app is currently showing
enum AppScreen {
    case chooser
    case login(server: ServerSelection)
    case volumeSelect(client: AFPClient)
    case browsing
}

/// A server selected for connection
struct ServerSelection {
    enum Transport {
        case etherTalk(interface: String, address: AppleTalkAddress)
        case tcp(host: String, port: UInt16)
        case udp(address: String, port: UInt16)
    }

    let name: String
    let transport: Transport
}

/// Main application state container
@MainActor
final class AppState {
    // MARK: - Screen Navigation

    @State var screen: AppScreen = .chooser

    // MARK: - Chooser State

    @State var discoveredServers: [DiscoveredServer] = []
    @State var selectedServerIndex: Int32 = -1
    @State var isDiscovering: Bool = false
    @State var discoveryError: String = ""
    @State var transportMode: Int32 = 0  // 0 = EtherTalk, 1 = TCP, 2 = UDP
    @State var tcpHost: String = ""
    @State var tcpPort: String = "548"
    @State var udpAddress: String = "0.0.0.0"
    @State var udpPort: String = "1029"
    @State var availableInterfaces: [String] = []
    @State var selectedInterfaceIndex: Int32 = 0
    @State var readOnlyMode: Bool = false
    @State var currentSchemeIndex: Int = 10  // Default: Lavender (index 10 in platinumSchemes)

    // MARK: - Login State

    @State var loginMode: Int32 = 1  // 0 = Guest, 1 = Registered User
    @State var username: String = ""
    @State var password: String = ""
    @State var savePassword: Bool = false
    @State var isConnecting: Bool = false
    @State var connectionError: String = ""
    @State var showErrorAlert: Bool = false
    @State var connectingServerName: String = ""

    // MARK: - Volume Selection State

    @State var volumes: [(name: String, hasPassword: Bool)] = []
    @State var selectedVolumeIndex: Int32 = 0
    @State var volumePassword: String = ""
    @State var isLoadingVolumes: Bool = false

    // MARK: - Browser State

    @State var browserSessions: [BrowserSession] = []

    // MARK: - Get Info Windows

    var getInfoWindows: [GetInfoEntry] = []

    /// Open a Get Info window for `item`, or focus the existing one.
    func openGetInfo(item: AFPFileInfo, session: BrowserSession) {
        if let existing = getInfoWindows.first(where: { $0.id == item.nodeID && $0.isOpen }) {
            SetWindowFocus.now("###getinfo_\(existing.id)")
            return
        }
        getInfoWindows.append(GetInfoEntry(item: item, session: session))
    }

    // MARK: - Focused Session (for global menu bar)

    /// The browser session whose window is currently focused (set during render)
    var focusedSession: BrowserSession? {
        return _focusedSession ?? browserSessions.first
    }
    var _focusedSession: BrowserSession?

    /// The Get Info entry whose window is currently focused (set during render)
    var _focusedGetInfo: GetInfoEntry?

    /// Close whichever window is currently focused (Get Info or browser)
    func closeCurrentWindow() {
        if let entry = _focusedGetInfo {
            entry.isOpen = false
            _focusedGetInfo = nil
        } else {
            focusedSession?.isOpen = false
        }
    }

    // MARK: - Saved Servers

    let savedServerStore = SavedServerStore()
    @State var selectedSavedIndex: Int32 = -1
    var pendingServerSelection: ServerSelection?  // Stashed for saving after volume open

    // MARK: - Active Connection

    var activeClient: AFPClient?
    var activeServerName: String = ""
    private var connectTask: Task<Void, Never>?
    private var openVolumeTask: Task<Void, Never>?

    // MARK: - Discovery

    var discoveryTask: Task<Void, Never>?

    func refreshInterfaces() {
        availableInterfaces = PlatformFactory.activeEthernetInterfaces()
        if availableInterfaces.isEmpty {
            availableInterfaces = ["(none)"]
        }
        if selectedInterfaceIndex < 0 || Int(selectedInterfaceIndex) >= availableInterfaces.count {
            selectedInterfaceIndex = 0
        }
    }

    func startDiscovery() {
        guard !isDiscovering else { return }
        guard !availableInterfaces.isEmpty, availableInterfaces[0] != "(none)" else {
            discoveryError = "No network interfaces available"
            return
        }

        let ifaceIdx = Int(selectedInterfaceIndex)
        guard ifaceIdx >= 0 && ifaceIdx < availableInterfaces.count else {
            discoveryError = "No valid network interface selected"
            return
        }
        let interface = availableInterfaces[ifaceIdx]
        isDiscovering = true
        discoveryError = ""
        discoveredServers = []

        discoveryTask = Task { @MainActor in
            let io = LocalAppleTalkService()
            var isOpen = false
            do {
                try await io.open(interface: interface, promiscuous: true)
                isOpen = true

                let localAddress = try await AppleTalkAddressAcquirer.acquire(interface: interface, io: io)
                try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)

                let nbpRequest = NBPBuilder.lookupPacket(
                    object: "=",
                    type: "AFPServer",
                    zone: "*",
                    id: UInt8.random(in: 1...255),
                    address: AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)
                )

                var servers: [String: DiscoveredServer] = [:]
                var lastLookup = Date.distantPast
                var lastUpdate = Date.distantPast

                while !Task.isCancelled {
                    // Send NBP lookup every 2 seconds
                    if Date().timeIntervalSince(lastLookup) >= 2.0 {
                        try await io.sendDDP(
                            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                            sourceSocket: 0x20,
                            protocolType: DDPConstants.protocolNBP,
                            payload: nbpRequest
                        )
                        try await io.sendDDP(
                            destination: AppleTalkAddress(network: localAddress.network, node: 0xFF, socket: NBPConstants.nisSocket),
                            sourceSocket: 0x20,
                            protocolType: DDPConstants.protocolNBP,
                            payload: nbpRequest
                        )
                        lastLookup = Date()
                    }

                    if let datagram = try await io.readDDP() {
                        if datagram.protocolType == DDPConstants.protocolNBP {
                            let tuples = NBPParser.parseLookupReply(datagram.payload)
                            for tuple in tuples {
                                let key = "\(tuple.object):\(tuple.type):\(tuple.zone)@\(tuple.network).\(tuple.node).\(tuple.socket)"

                                let server = DiscoveredServer(
                                    object: tuple.object,
                                    type: tuple.type,
                                    zone: tuple.zone,
                                    network: tuple.network,
                                    node: tuple.node,
                                    socket: tuple.socket,
                                    lastSeen: Date(),
                                    isUnavailable: false
                                )
                                servers[key] = server
                            }
                        }
                    } else {
                        // Avoid busy-spinning when no packets are queued
                        try await Task.sleep(for: .milliseconds(10))
                    }

                    // Update state every 0.5 seconds
                    if Date().timeIntervalSince(lastUpdate) >= 0.5 {
                        let now = Date()
                        for (key, server) in servers {
                            if now.timeIntervalSince(server.lastSeen) >= 30.0 {
                                servers.removeValue(forKey: key)
                            }
                        }

                        let sorted = servers.values.sorted {
                            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
                        }
                        self.discoveredServers = sorted
                        lastUpdate = now
                    }
                }
            } catch is CancellationError {
                // Normal cancellation
            } catch {
                self.discoveryError = error.localizedDescription
            }

            if isOpen {
                await io.close()
            }
            self.isDiscovering = false
        }
    }

    func stopDiscovery() {
        discoveryTask?.cancel()
        discoveryTask = nil
        isDiscovering = false
    }

    // MARK: - Connection

    func connectToServer(_ selection: ServerSelection) {
        connectTask?.cancel()
        isConnecting = true
        connectionError = ""
        showErrorAlert = false
        connectingServerName = selection.name

        let currentLoginMode = loginMode
        let currentUsername = username
        let currentPassword = password
        let currentReadOnly = readOnlyMode

        connectTask = Task { @MainActor in
            var createdClient: AFPClient?
            do {
                let transport: AFPTransport
                switch selection.transport {
                case .etherTalk(let interface, let address):
                    transport = AppleTalkTransport(
                        interface: interface,
                        serverSLS: address,
                        localNode: 1,
                        ioFactory: { LocalAppleTalkService() }
                    )
                case .tcp(let host, let port):
                    transport = DSITransport(host: host, port: port)
                case .udp(let address, let port):
                    transport = AppleTalkTransport(
                        interface: "\(address):\(port)",
                        serverSLS: AppleTalkAddress(network: 0, node: 0, socket: 0),
                        localNode: 1,
                        ioFactory: { AppleTalkUDPTunnelService(defaultPort: port) }
                    )
                }

                let client = AFPClient(transport: transport)
                createdClient = client
                try await client.connect()
                try Task.checkCancellation()

                if currentLoginMode == 0 {
                    try await client.loginGuest()
                } else {
                    try await client.login(username: currentUsername, password: currentPassword)
                }
                try Task.checkCancellation()

                if currentReadOnly {
                    await client.setReadOnly(true)
                }

                // Close any previously active client before replacing
                if let oldClient = activeClient {
                    Task {
                        await oldClient.disconnect()
                    }
                }

                activeClient = client
                activeServerName = selection.name
                pendingServerSelection = selection

                // Get volumes
                let vols = try await client.getVolumes()
                try Task.checkCancellation()
                volumes = vols
                selectedVolumeIndex = 0

                // If a saved server had a last volume, pre-select it
                if let saved = savedServerStore.servers.first(where: { s in
                    self.matchesSavedServer(s, selection: selection)
                }), !saved.lastVolume.isEmpty {
                    if let idx = vols.firstIndex(where: { $0.name == saved.lastVolume }) {
                        selectedVolumeIndex = Int32(idx)
                    }
                }

                screen = .volumeSelect(client: client)
            } catch is CancellationError {
                if let client = createdClient {
                    await client.disconnect()
                }
            } catch {
                if let client = createdClient {
                    await client.disconnect()
                }
                connectionError = error.localizedDescription
                showErrorAlert = true
            }
            isConnecting = false
        }
    }

    func openVolume() {
        guard let client = activeClient else { return }
        let volIndex = Int(selectedVolumeIndex)
        guard volIndex >= 0, volIndex < volumes.count else { return }
        let vol = volumes[volIndex]
        let volName = vol.name
        let volPass: String? = (vol.hasPassword && !volumePassword.isEmpty) ? volumePassword : nil

        openVolumeTask?.cancel()
        isLoadingVolumes = true
        connectionError = ""
        openVolumeTask = Task { @MainActor in
            do {
                let volumeID = try await client.openVolume(name: volName, password: volPass)
                let session = BrowserSession(
                    client: client,
                    volumeID: volumeID,
                    volumeName: volName,
                    serverName: activeServerName,
                    ownsVolume: true
                )
                try await session.loadDirectory()
                browserSessions.append(session)

                // Save server to history (Keychain only if user opted in)
                if let selection = pendingServerSelection {
                    saveServer(selection: selection, volumeName: volName)
                }

                // Clear passwords from memory once authenticated
                password = ""
                volumePassword = ""
                screen = .browsing
            } catch is CancellationError {
                // Ignore
            } catch {
                connectionError = error.localizedDescription
                showErrorAlert = true
            }
            isLoadingVolumes = false
        }
    }

    func handleClosedSessions(_ closed: [BrowserSession]) {
        guard !closed.isEmpty else { return }
        for session in closed {
            // Only close the AFP volume if no remaining open window shares the same volumeID
            let stillOpenSameVolume = browserSessions.contains { $0.isOpen && $0.volumeID == session.volumeID }
            Task {
                await session.close(closeVolume: !stillOpenSameVolume)
            }
        }
    }

    func goBackToChooser() {
        stopDiscovery()
        connectTask?.cancel()
        connectTask = nil
        openVolumeTask?.cancel()
        openVolumeTask = nil

        let sessionsToClose = browserSessions
        let clientToClose = activeClient
        browserSessions = []
        getInfoWindows = []
        _focusedSession = nil
        _focusedGetInfo = nil
        activeClient = nil
        pendingServerSelection = nil
        volumes = []

        if !sessionsToClose.isEmpty || clientToClose != nil {
            Task {
                var closedVolumeIDs: Set<UInt16> = []
                for session in sessionsToClose {
                    let shouldCloseVol = closedVolumeIDs.insert(session.volumeID).inserted
                    await session.close(closeVolume: shouldCloseVol)
                }
                if let client = clientToClose {
                    await client.disconnect()
                }
            }
        }

        username = ""
        password = ""
        volumePassword = ""
        savePassword = false
        connectionError = ""
        discoveryError = ""
        selectedServerIndex = -1
        selectedSavedIndex = -1
        screen = .chooser
    }

    // MARK: - Saved Server Helpers

    private func saveServer(selection: ServerSelection, volumeName: String) {
        let transportType: String
        let host: String
        let port: UInt16
        let iface: String?

        switch selection.transport {
        case .tcp(let h, let p):
            transportType = "tcp"
            host = h
            port = p
            iface = nil
        case .etherTalk(let i, let addr):
            transportType = "ethertalk"
            host = "\(addr.network).\(addr.node).\(addr.socket)"
            port = 0
            iface = i
        case .udp(let addr, let p):
            transportType = "udp"
            host = addr
            port = p
            iface = nil
        }

        let shouldSaveSecrets = savePassword && loginMode != 0
        let saved = SavedServer(
            name: activeServerName,
            transportType: transportType,
            host: host,
            port: port,
            interface: iface,
            isGuest: loginMode == 0,
            username: username,
            lastVolume: volumeName,
            hasSavedPassword: shouldSaveSecrets,
            lastConnected: Date()
        )
        savedServerStore.save(
            server: saved,
            password: shouldSaveSecrets ? password : nil,
            volumePassword: shouldSaveSecrets ? volumePassword : nil
        )
    }

    func matchesSavedServer(_ saved: SavedServer, selection: ServerSelection) -> Bool {
        switch selection.transport {
        case .tcp(let h, let p):
            return saved.transportType == "tcp" && saved.host == h && saved.port == p
        case .etherTalk(_, let addr):
            return saved.transportType == "ethertalk" && saved.host == "\(addr.network).\(addr.node).\(addr.socket)"
        case .udp(let a, let p):
            return saved.transportType == "udp" && saved.host == a && saved.port == p
        }
    }

    /// Restore fields from a saved server and initiate connection
    func connectSavedServer(_ saved: SavedServer) {
        // Fill in login fields
        loginMode = saved.isGuest ? 0 : 1
        username = saved.username
        if saved.hasSavedPassword && !saved.isGuest {
            password = GUIKeychain.loadLoginPassword(account: saved.key) ?? ""
            volumePassword = GUIKeychain.loadVolumePassword(account: saved.key) ?? ""
            savePassword = true
        } else {
            password = ""
            volumePassword = ""
            savePassword = false
        }

        // Build selection with safe bounds validation
        let selection: ServerSelection
        switch saved.transportType {
        case "tcp":
            selection = ServerSelection(
                name: saved.name,
                transport: .tcp(host: saved.host, port: saved.port)
            )
        case "ethertalk":
            let parts = saved.host.split(separator: ".")
            guard parts.count == 3,
                  let net = UInt16(parts[0]),
                  let node = UInt8(parts[1]),
                  let sock = UInt8(parts[2]) else {
                connectionError = "Invalid saved AppleTalk address: \(saved.host)"
                showErrorAlert = true
                return
            }
            let addr = AppleTalkAddress(network: net, node: node, socket: sock)
            let iface = (saved.interface?.isEmpty == false)
                ? saved.interface!
                : (availableInterfaces.first(where: { $0 != "(none)" }) ?? "")
            guard !iface.isEmpty else {
                connectionError = "No Ethernet interface available for AppleTalk connection"
                showErrorAlert = true
                return
            }
            selection = ServerSelection(
                name: saved.name,
                transport: .etherTalk(interface: iface, address: addr)
            )
        case "udp":
            selection = ServerSelection(
                name: saved.name,
                transport: .udp(address: saved.host, port: saved.port)
            )
        default:
            return
        }

        // If registered user has no stored password, show LoginScreen so user can enter it
        if !saved.isGuest && password.isEmpty {
            screen = .login(server: selection)
            return
        }

        connectToServer(selection)
    }
}
