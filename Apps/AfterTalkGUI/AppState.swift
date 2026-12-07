// AppState.swift
// AfterTalkGUI
//
// Global application state — supports multiple simultaneous AFP servers,
// volumes, Finder browser windows, Get Info windows, and Chooser/Login flows.

import Foundation
import SwiftImGui
import AFPProtocol
import AppleTalkCore
import Shared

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

/// State for an open Volume Selection window bound to an authenticated AFPClient
@MainActor
final class VolumeSelectState {
    let client: AFPClient
    let serverName: String
    let machineType: String
    let selection: ServerSelection
    @State var volumes: [(name: String, hasPassword: Bool)]
    @State var selectedVolumeIndex: Int32
    @State var volumePassword: String
    @State var isLoadingVolumes: Bool = false
    @State var error: String = ""
    @State var isOpen: Bool = true

    init(
        client: AFPClient,
        serverName: String,
        machineType: String,
        selection: ServerSelection,
        volumes: [(name: String, hasPassword: Bool)],
        selectedVolumeIndex: Int32,
        volumePassword: String
    ) {
        self.client = client
        self.serverName = serverName
        self.machineType = machineType
        self.selection = selection
        self.volumes = volumes
        self.selectedVolumeIndex = selectedVolumeIndex
        self.volumePassword = volumePassword
    }
}

/// Clipboard contents for server-side Copy / Paste between Finder windows
@MainActor
struct FileClipboard {
    let client: AFPClient
    let volumeID: UInt16
    let sourceDirectoryID: UInt32
    let items: [AFPFileInfo]
}

/// Active cross-window drag payload for dragging items across open Finder windows
@MainActor
struct ActiveDragPayload {
    let sourceSession: BrowserSession
    let sourceDirectoryID: UInt32
    let items: [AFPFileInfo]
}

/// Tracks which top-level window was most recently focused (for Cmd+W)
enum FocusedWindowKind {
    case chooser
    case login
    case volumeSelect
    case browser(BrowserSession)
    case getInfo(GetInfoEntry)
}

/// Main application state container
@MainActor
final class AppState {
    private static let schemeDefaultsKey = "AfterTalkGUI.PlatinumSchemeIndex"

    // MARK: - Window Visibility State

    @State var showChooser: Bool = true
    @State var showWidgetGallery: Bool = false
    /// When set, the widget gallery captures itself to this path after a few frames.
    var widgetGalleryCapturePath: String?
    var widgetGalleryShouldExit: Bool = false
    var loginServer: ServerSelection?
    var volumeSelectState: VolumeSelectState?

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
    var hasAutoStartedDiscovery: Bool = false

    // MARK: - Login State

    @State var loginMode: Int32 = 1  // 0 = Guest, 1 = Registered User
    @State var username: String = ""
    @State var password: String = ""
    @State var savePassword: Bool = false
    @State var isConnecting: Bool = false
    @State var connectionError: String = ""
    @State var errorAlertTitle: String = "The connection could not be made."
    @State var showErrorAlert: Bool = false
    @State var connectingServerName: String = ""

    // Pending password remembered across Login -> VolumeSelect for Keychain save
    private var pendingVolumePassword: String = ""

    // MARK: - Browser State

    @State var browserSessions: [BrowserSession] = []

    // MARK: - Get Info Windows

    var getInfoWindows: [GetInfoEntry] = []

    /// Clipboard & drag state
    var fileClipboard: FileClipboard?
    var activeDrag: ActiveDragPayload?

    /// Open a Get Info window for `item`, or focus the existing one.
    func openGetInfo(item: AFPFileInfo, session: BrowserSession) {
        if let existing = getInfoWindows.first(where: {
            $0.id == item.nodeID && $0.session.volumeID == session.volumeID
                && ObjectIdentifier($0.session.client) == ObjectIdentifier(session.client)
                && $0.isOpen
        }) {
            existing.refreshFrom(item: item)
            SetWindowFocus.now("###getinfo_\(existing.windowID)")
            return
        }
        getInfoWindows.append(GetInfoEntry(item: item, session: session))
    }

    // MARK: - Focus Tracking (for global menu bar & Cmd+W)

    var focusedSession: BrowserSession? {
        if let s = _focusedSession, s.isOpen {
            return s
        }
        return browserSessions.first(where: { $0.isOpen })
    }
    var _focusedSession: BrowserSession?
    var _focusedGetInfo: GetInfoEntry?
    var _focusedWindow: FocusedWindowKind?

    var hasOpenBrowser: Bool {
        browserSessions.contains(where: { $0.isOpen })
    }

    /// Close whichever window is currently focused
    func closeCurrentWindow() {
        switch _focusedWindow {
        case .getInfo(let entry):
            entry.isOpen = false
            _focusedGetInfo = nil
            _focusedWindow = nil
        case .browser(let session):
            session.isOpen = false
            if _focusedSession === session { _focusedSession = nil }
            _focusedWindow = nil
        case .volumeSelect:
            dismissVolumeSelect()
            _focusedWindow = nil
        case .login:
            cancelLogin()
            _focusedWindow = nil
        case .chooser:
            if hasOpenBrowser {
                stopDiscovery()
                showChooser = false
                _focusedWindow = nil
            }
        case nil:
            if let entry = _focusedGetInfo {
                entry.isOpen = false
                _focusedGetInfo = nil
            } else if let session = focusedSession {
                session.isOpen = false
            } else if volumeSelectState != nil {
                dismissVolumeSelect()
            } else if loginServer != nil {
                cancelLogin()
            }
        }
    }

    /// Show (or bring to front) the Chooser window without disturbing open Finder windows.
    func openChooserWindow() {
        showChooser = true
        if availableInterfaces.isEmpty {
            refreshInterfaces()
        }
        autoStartDiscoveryIfNeeded()
        SetWindowFocus.now("Chooser")
    }

    /// Show a persistent Mac OS 9 Stop-sign error alert.
    func showError(title: String = "An error occurred.", message: String) {
        errorAlertTitle = title
        connectionError = message
        showErrorAlert = true
    }

    // MARK: - Color Scheme Persistence

    init() {
        if let stored = UserDefaults.standard.object(forKey: Self.schemeDefaultsKey) as? Int,
           stored >= 0, stored < platinumSchemes.count {
            currentSchemeIndex = stored
        }
    }

    func selectScheme(_ index: Int) {
        guard index >= 0, index < platinumSchemes.count else { return }
        currentSchemeIndex = index
        platinumSchemes[index].apply()
        UserDefaults.standard.set(index, forKey: Self.schemeDefaultsKey)
    }

    func applyCurrentScheme() {
        guard currentSchemeIndex >= 0, currentSchemeIndex < platinumSchemes.count else { return }
        platinumSchemes[currentSchemeIndex].apply()
    }

    // MARK: - Saved Servers

    let savedServerStore = SavedServerStore()
    @State var selectedSavedIndex: Int32 = -1

    // MARK: - Active Connections (multi-server)

    private var managedClients: [ObjectIdentifier: AFPClient] = [:]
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

    func autoStartDiscoveryIfNeeded() {
        guard !hasAutoStartedDiscovery else { return }
        guard transportMode == 0, !isDiscovering else { return }
        guard !availableInterfaces.isEmpty, availableInterfaces[0] != "(none)" else { return }
        hasAutoStartedDiscovery = true
        startDiscovery()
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

    func beginLogin(for selection: ServerSelection) {
        stopDiscovery()
        connectionError = ""
        loginServer = selection
        // Pre-populate username/mode if matching saved server exists
        if let saved = savedServerStore.servers.first(where: { matchesSavedServer($0, selection: selection) }) {
            loginMode = saved.isGuest ? 0 : 1
            username = saved.username
            if saved.hasSavedPassword && !saved.isGuest {
                password = GUIKeychain.loadLoginPassword(account: saved.key) ?? ""
                pendingVolumePassword = GUIKeychain.loadVolumePassword(account: saved.key) ?? ""
                savePassword = true
            } else {
                password = ""
                pendingVolumePassword = ""
                savePassword = false
            }
        }
    }

    func cancelLogin() {
        connectTask?.cancel()
        connectTask = nil
        isConnecting = false
        loginServer = nil
        password = ""
        pendingVolumePassword = ""
        connectionError = ""
        if !hasOpenBrowser && volumeSelectState == nil {
            showChooser = true
        }
    }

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

                // Get volumes & server metadata
                let vols = try await client.getVolumes()
                try Task.checkCancellation()

                let reportedName = await client.serverName
                let resolvedServerName = (!reportedName.isEmpty && reportedName != "Unknown")
                    ? reportedName
                    : selection.name
                let machineType = await client.machineType

                var preselectedIdx: Int32 = 0
                if let saved = savedServerStore.servers.first(where: { s in
                    self.matchesSavedServer(s, selection: selection)
                }), !saved.lastVolume.isEmpty {
                    if let idx = vols.firstIndex(where: { $0.name == saved.lastVolume }) {
                        preselectedIdx = Int32(idx)
                    }
                }

                // If another VolumeSelect window was open and unused, clean it up first
                if let oldVolSelect = volumeSelectState {
                    releaseClientIfUnused(oldVolSelect.client)
                }

                managedClients[ObjectIdentifier(client)] = client
                loginServer = nil
                volumeSelectState = VolumeSelectState(
                    client: client,
                    serverName: resolvedServerName,
                    machineType: machineType,
                    selection: selection,
                    volumes: vols,
                    selectedVolumeIndex: preselectedIdx,
                    volumePassword: pendingVolumePassword
                )
            } catch is CancellationError {
                if let client = createdClient {
                    await client.disconnect()
                }
            } catch {
                if let client = createdClient {
                    await client.disconnect()
                }
                showError(title: "The connection could not be made.", message: error.localizedDescription)
            }
            isConnecting = false
        }
    }

    func openVolume(keepDialogOpen: Bool = false) {
        guard let vs = volumeSelectState else { return }
        let volIndex = Int(vs.selectedVolumeIndex)
        guard volIndex >= 0, volIndex < vs.volumes.count else { return }
        let vol = vs.volumes[volIndex]
        let volName = vol.name
        let volPass: String? = (vol.hasPassword && !vs.volumePassword.isEmpty) ? vs.volumePassword : nil

        // If this volume is already open on this client, just focus it
        if let existing = browserSessions.first(where: {
            $0.isOpen && ObjectIdentifier($0.client) == ObjectIdentifier(vs.client)
                && $0.volumeName == volName && $0.currentDirectoryID == 2
        }) {
            SetWindowFocus.now("###browser_\(existing.id)")
            if !keepDialogOpen {
                volumeSelectState = nil
                showChooser = false
            }
            return
        }

        openVolumeTask?.cancel()
        vs.isLoadingVolumes = true
        vs.error = ""
        let client = vs.client
        let serverName = vs.serverName
        let selection = vs.selection

        openVolumeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let volumeID = try await client.openVolume(name: volName, password: volPass)
                let session = BrowserSession(
                    client: client,
                    volumeID: volumeID,
                    volumeName: volName,
                    serverName: serverName,
                    ownsVolume: true
                )
                session.onError = { [weak self] message in
                    self?.showError(title: "The operation could not be completed.", message: message)
                }
                try await session.loadDirectory()
                self.browserSessions.append(session)

                // Save server to history (Keychain only if user opted in)
                self.saveServer(
                    selection: selection,
                    serverName: serverName,
                    volumeName: volName,
                    volumePassword: vs.volumePassword
                )

                // Clear passwords from memory once authenticated
                if !keepDialogOpen {
                    self.password = ""
                    self.pendingVolumePassword = ""
                    vs.volumePassword = ""
                    self.volumeSelectState = nil
                    self.showChooser = false
                } else {
                    vs.volumePassword = ""
                }
            } catch is CancellationError {
                // Ignore
            } catch {
                vs.error = error.localizedDescription
                self.showError(title: "The volume \"\(volName)\" could not be opened.", message: error.localizedDescription)
            }
            vs.isLoadingVolumes = false
        }
    }

    func dismissVolumeSelect() {
        openVolumeTask?.cancel()
        openVolumeTask = nil
        if let vs = volumeSelectState {
            let client = vs.client
            vs.volumePassword = ""
            volumeSelectState = nil
            releaseClientIfUnused(client)
        }
        password = ""
        pendingVolumePassword = ""
        if !hasOpenBrowser && loginServer == nil {
            showChooser = true
        }
    }

    func handleClosedSessions(_ closed: [BrowserSession]) {
        guard !closed.isEmpty else { return }
        for session in closed {
            let clientID = ObjectIdentifier(session.client)
            // Only close the AFP volume if no remaining open window shares the same client + volumeID
            let stillOpenSameVolume = browserSessions.contains {
                $0.isOpen && ObjectIdentifier($0.client) == clientID && $0.volumeID == session.volumeID
            }
            // Close any Get Info windows belonging to this closed session
            for entry in getInfoWindows where entry.session === session {
                entry.isOpen = false
            }
            if _focusedSession === session {
                _focusedSession = nil
            }
            if activeDrag?.sourceSession === session {
                activeDrag = nil
            }
            Task { @MainActor in
                await session.close(closeVolume: !stillOpenSameVolume)
                self.releaseClientIfUnused(session.client)
            }
        }
    }

    private func releaseClientIfUnused(_ client: AFPClient) {
        let clientID = ObjectIdentifier(client)
        let usedByBrowser = browserSessions.contains {
            $0.isOpen && ObjectIdentifier($0.client) == clientID
        }
        let usedByVolumeSelect = volumeSelectState.map {
            ObjectIdentifier($0.client) == clientID
        } ?? false
        if !usedByBrowser && !usedByVolumeSelect {
            managedClients.removeValue(forKey: clientID)
            if let clip = fileClipboard, ObjectIdentifier(clip.client) == clientID {
                fileClipboard = nil
            }
            Task {
                await client.disconnect()
            }
        }
    }

    /// Cleanly close all open AFP volumes and disconnect all clients on app quit.
    func disconnectAll() {
        stopDiscovery()
        connectTask?.cancel()
        connectTask = nil
        openVolumeTask?.cancel()
        openVolumeTask = nil

        let sessionsToClose = browserSessions
        let clientsToClose = Array(managedClients.values)
        browserSessions = []
        getInfoWindows = []
        volumeSelectState = nil
        loginServer = nil
        managedClients = [:]
        _focusedSession = nil
        _focusedGetInfo = nil
        _focusedWindow = nil
        fileClipboard = nil
        activeDrag = nil

        guard !sessionsToClose.isEmpty || !clientsToClose.isEmpty else { return }

        // Run a brief bounded cleanup so AFP servers receive FPLogout cleanly before exit
        let group = DispatchGroup()
        group.enter()
        Task.detached(priority: .userInitiated) {
            var closedVolumes: Set<String> = []
            for session in sessionsToClose {
                let key = "\(ObjectIdentifier(session.client)):\(session.volumeID)"
                let shouldCloseVol = closedVolumes.insert(key).inserted
                await session.close(closeVolume: shouldCloseVol)
            }
            for client in clientsToClose {
                await client.disconnect()
            }
            group.leave()
        }
        _ = group.wait(timeout: .now() + 1.5)
    }

    // MARK: - Saved Server Helpers

    private func saveServer(
        selection: ServerSelection,
        serverName: String,
        volumeName: String,
        volumePassword: String
    ) {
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
            name: serverName,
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
        loginMode = saved.isGuest ? 0 : 1
        username = saved.username
        if saved.hasSavedPassword && !saved.isGuest {
            password = GUIKeychain.loadLoginPassword(account: saved.key) ?? ""
            pendingVolumePassword = GUIKeychain.loadVolumePassword(account: saved.key) ?? ""
            savePassword = true
        } else {
            password = ""
            pendingVolumePassword = ""
            savePassword = false
        }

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
                showError(title: "Invalid Server Address", message: "Invalid saved AppleTalk address: \(saved.host)")
                return
            }
            let addr = AppleTalkAddress(network: net, node: node, socket: sock)
            let iface = (saved.interface?.isEmpty == false)
                ? saved.interface!
                : (availableInterfaces.first(where: { $0 != "(none)" }) ?? "")
            guard !iface.isEmpty else {
                showError(title: "No Network Interface", message: "No Ethernet interface available for AppleTalk connection")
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
            loginServer = selection
            return
        }

        connectToServer(selection)
    }
}
