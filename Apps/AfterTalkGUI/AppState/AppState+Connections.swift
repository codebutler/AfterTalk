// AppState+Connections.swift
// AfterTalkGUI
//
// AFP login, session lifecycle, volume opening, Finder mounting, and disconnect flows.

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import ClassicMacArchives
import PAPProtocol
import Shared

extension AppState {
    // MARK: - Connection Flow

    func connectSLPServer(_ server: SLPAFPServer) {
        guard server.hasCompatibleUAM else { return }
        let selection = ServerSelection(
            name: server.displayName,
            transport: .tcp(host: server.host, port: server.port)
        )
        beginLogin(for: selection)
    }

    func connectBonjourServer(_ server: BonjourAFPServer) {
        guard server.hasCompatibleUAM else { return }
        if let host = server.resolvedHost, !host.isEmpty {
            let selection = ServerSelection(
                name: server.displayName,
                transport: .tcp(host: host, port: server.port),
                bonjourName: server.serviceName
            )
            beginLogin(for: selection)
            return
        }

        // User clicked before initial resolution finished; resolve on demand.
        connectTask?.cancel()
        isConnecting = true
        connectingServerName = server.displayName
        connectionError = ""
        showErrorAlert = false

        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolved = await self.bonjourBrowser.resolveEndpoint(for: server.id)
            self.isConnecting = false
            guard !Task.isCancelled else { return }
            if let (host, port) = resolved {
                let selection = ServerSelection(
                    name: server.displayName,
                    transport: .tcp(host: host, port: port),
                    bonjourName: server.serviceName
                )
                self.beginLogin(for: selection)
            } else {
                self.showError(
                    title: "The server could not be found.",
                    message: "Could not resolve the network address for \"\(server.displayName)\"."
                )
            }
        }
    }

    func beginLogin(for selection: ServerSelection) {
        stopAppleTalkDiscovery()
        connectionError = ""
        loginServer = selection

        // Always reset auth state cleanly before optionally restoring matching saved credentials
        loginMode = 1
        username = ""
        password = ""
        pendingVolumePassword = ""
        savePassword = false

        if let saved = savedServerStore.servers.first(where: { matchesSavedServer($0, selection: selection) }) {
            loginMode = saved.isGuest ? 0 : 1
            username = saved.username
            if saved.hasSavedPassword && !saved.isGuest {
                password = loadLoginPassword(for: saved) ?? ""
                pendingVolumePassword = loadVolumePassword(for: saved) ?? ""
                savePassword = true
            }
        }
        SetWindowFocus.now(AfterTalkWindowID.login)
    }

    func cancelLogin() {
        connectTask?.cancel()
        connectTask = nil
        isConnecting = false
        loginServer = nil
        password = ""
        pendingVolumePassword = ""
        connectionError = ""
        preferFinderDestinationOnNextConnect = false
        if showChooser {
            startBonjourDiscovery()
            if appleTalkBrowsingMode == 1 && !isDiscovering {
                startDiscovery()
            }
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
        let currentSavePassword = savePassword
        let localNode = parsedGlobalLocalNode
        let useXPC: Bool = {
            switch selection.transport {
            case .etherTalk(let iface, _): return shouldUseHelper(forInterface: iface)
            case .ltoUDP, .tashTalk, .aurp: return false
            case .tcp: return shouldUseHelper(forInterface: nil)
            }
        }()

        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var createdClient: AFPClient?
            do {
                let transport: AFPTransport
                switch selection.transport {
                case .etherTalk(let interface, let address):
                    transport = AppleTalkTransport(
                        interface: interface,
                        serverSLS: address,
                        localNode: localNode,
                        ioFactory: { @Sendable () -> AppleTalkDatagramIO in
                            #if os(macOS)
                            if useXPC { return XPCDDPDatagramIO() }
                            #endif
                            return LocalAppleTalkService()
                        }
                    )
                case .ltoUDP(let group, let port, let address):
                    transport = AppleTalkTransport(
                        interface: LToUDPConstants.interfaceString(group: group, port: port),
                        serverSLS: address,
                        localNode: localNode,
                        ioFactory: { @Sendable () -> AppleTalkDatagramIO in
                            LToUDPService(group: group, port: port)
                        }
                    )
                case .tashTalk(let device, let address):
                    transport = AppleTalkTransport(
                        interface: TashTalkConstants.interfaceString(device: device),
                        serverSLS: address,
                        localNode: localNode,
                        ioFactory: { @Sendable () -> AppleTalkDatagramIO in
                            TashTalkService(devicePath: device)
                        }
                    )
                case .aurp(let peerHost, let peerPort, let localPort, let address):
                    transport = AppleTalkTransport(
                        interface: AURPConstants.interfaceString(
                            peerHost: peerHost,
                            peerPort: peerPort,
                            localPort: localPort
                        ),
                        serverSLS: address,
                        localNode: localNode,
                        ioFactory: { @Sendable () -> AppleTalkDatagramIO in
                            AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                        }
                    )
                case .tcp(let host, let port):
                    #if os(macOS)
                    transport = useXPC
                        ? DSITransport(frameTransport: XPCDSIFrameTransport(host: host, port: port))
                        : DSITransport(host: host, port: port)
                    #else
                    transport = DSITransport(host: host, port: port)
                    #endif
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

                // Get volumes & server metadata
                let vols = try await client.getVolumes()
                try Task.checkCancellation()

                let reportedName = await client.serverName
                let resolvedServerName = (!reportedName.isEmpty && reportedName != "Unknown")
                    ? reportedName
                    : selection.name
                let machineType = await client.machineType
                let afpVersionStr = await client.afpVersion.rawValue

                let matchingSaved = savedServerStore.servers.first(where: { s in
                    self.matchesSavedServer(s, selection: selection)
                })

                var preselectedIdx: Int32 = 0
                if let saved = matchingSaved, !saved.lastVolume.isEmpty,
                   let idx = vols.firstIndex(where: { $0.name == saved.lastVolume }) {
                    preselectedIdx = Int32(idx)
                }

                let defaultDest: Int32
                if preferFinderDestinationOnNextConnect && fskitService.extensionStatus.isWorking {
                    defaultDest = 1
                } else if let saved = matchingSaved, saved.preferredOpenInFinder && fskitService.extensionStatus.isWorking {
                    defaultDest = 1
                } else {
                    defaultDest = 0
                }
                let defaultReadOnly = matchingSaved?.preferredReadOnly ?? false
                preferFinderDestinationOnNextConnect = false

                // If another VolumeSelect window was open and unused, clean it up first
                if let oldVolSelect = volumeSelectState {
                    releaseClientIfUnused(oldVolSelect.client)
                }

                managedClients[ObjectIdentifier(client)] = client
                clientContexts[ObjectIdentifier(client)] = ClientConnectionContext(
                    selection: selection,
                    username: currentUsername,
                    password: currentPassword,
                    isGuest: currentLoginMode == 0,
                    savePassword: currentSavePassword
                )
                startListeningForServerEvents(
                    client: client,
                    serverName: resolvedServerName,
                    machineType: machineType,
                    afpVersionString: afpVersionStr
                )
                loginServer = nil
                volumeSelectState = VolumeSelectState(
                    client: client,
                    serverName: resolvedServerName,
                    machineType: machineType,
                    selection: selection,
                    username: currentUsername,
                    password: currentPassword,
                    isGuest: currentLoginMode == 0,
                    savePassword: currentSavePassword,
                    volumes: vols,
                    selectedVolumeIndex: preselectedIdx,
                    volumePassword: pendingVolumePassword,
                    openDestination: defaultDest,
                    openReadOnly: defaultReadOnly
                )
                SetWindowFocus.now(AfterTalkWindowID.volumeSelect)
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
        if vs.openDestination == 1 {
            mountSelectedVolumeInFinder()
            return
        }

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
                stopDiscovery()
            }
            return
        }

        openVolumeTask?.cancel()
        vs.isLoadingVolumes = true
        vs.error = ""
        let client = vs.client
        let serverName = vs.serverName
        let selection = vs.selection
        let requestedReadOnly = vs.openReadOnly

        openVolumeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                await client.setReadOnly(requestedReadOnly)
                let volumeID = try await client.openVolume(name: volName, password: volPass)
                let session = BrowserSession(
                    client: client,
                    volumeID: volumeID,
                    volumeName: volName,
                    serverName: serverName,
                    ownsVolume: true,
                    volumePassword: volPass,
                    isReadOnly: requestedReadOnly
                )
                session.onError = { [weak self] message in
                    self?.showError(title: "The operation could not be completed.", message: message)
                }
                try await session.loadDirectory()
                self.browserSessions.append(session)

                // Save server to history using the authenticated session's own credentials
                self.saveServer(
                    selection: selection,
                    serverName: serverName,
                    volumeName: volName,
                    volumePassword: vs.volumePassword,
                    isGuest: vs.isGuest,
                    username: vs.username,
                    password: vs.password,
                    savePassword: vs.savePassword,
                    preferredReadOnly: requestedReadOnly,
                    preferredOpenInFinder: false
                )

                // Clear passwords from memory once authenticated
                if !keepDialogOpen {
                    self.password = ""
                    self.pendingVolumePassword = ""
                    vs.volumePassword = ""
                    self.volumeSelectState = nil
                    self.showChooser = false
                    self.stopDiscovery()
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
    }

    func handleClosedSessions(_ closed: [BrowserSession]) {
        guard !closed.isEmpty else { return }
        for session in closed {
            let clientID = ObjectIdentifier(session.client)
            let stillOpenSameVolume = browserSessions.contains {
                $0.isOpen && ObjectIdentifier($0.client) == clientID && $0.volumeID == session.volumeID
            }
            for entry in getInfoWindows where entry.session === session {
                entry.isOpen = false
            }
            for entry in connectionInfoWindows where entry.session === session {
                entry.isOpen = false
            }
            if _focusedSession === session {
                _focusedSession = nil
            }
            if case .browser(let focused) = _focusedWindow, focused === session {
                _focusedWindow = nil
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
            clientEventTasks.removeValue(forKey: clientID)?.cancel()
            clientNoticeStates.removeValue(forKey: clientID)
            managedClients.removeValue(forKey: clientID)
            clientContexts.removeValue(forKey: clientID)
            if let clip = fileClipboard, ObjectIdentifier(clip.client) == clientID {
                fileClipboard = nil
            }
            Task {
                await client.disconnect()
            }
        }
    }

    /// Mount the selected volume from VolumeSelect directly in macOS Finder via FSKit.
    func mountSelectedVolumeInFinder() {
        guard let vs = volumeSelectState else { return }
        let volIndex = Int(vs.selectedVolumeIndex)
        guard volIndex >= 0, volIndex < vs.volumes.count else { return }
        let vol = vs.volumes[volIndex]
        let volPass: String? = (vol.hasPassword && !vs.volumePassword.isEmpty) ? vs.volumePassword : nil

        saveServer(
            selection: vs.selection,
            serverName: vs.serverName,
            volumeName: vol.name,
            volumePassword: vs.volumePassword,
            isGuest: vs.isGuest,
            username: vs.username,
            password: vs.password,
            savePassword: vs.savePassword,
            preferredReadOnly: vs.openReadOnly,
            preferredOpenInFinder: true
        )
        fskitService.mountVolume(
            selection: vs.selection,
            volumeName: vol.name,
            volumePassword: volPass,
            username: vs.username,
            password: vs.password,
            isGuest: vs.isGuest,
            readOnly: vs.openReadOnly,
            keepPasswordInKeychain: vs.savePassword,
            revealInFinder: true
        )
        dismissVolumeSelect()
        showChooser = false
        stopDiscovery()
        openMountedVolumesWindow()
    }

    /// Disconnect/put away the focused AFP browser volume (closes all browser windows for that volume).
    func disconnectFocusedSession() {
        guard let session = focusedSession else { return }
        let clientID = ObjectIdentifier(session.client)
        let volID = session.volumeID
        for s in browserSessions where ObjectIdentifier(s.client) == clientID && s.volumeID == volID {
            s.isOpen = false
        }
    }

    /// Mount the active Platinum Finder browser session's volume in the host OS (FSKit on macOS, FUSE on Linux).
    func mountFocusedSessionInFinder() {
        guard fskitService.extensionStatus.isWorking else {
            openFinderIntegrationWindow()
            showError(
                title: mountLabels.mountUnavailableAlertTitle,
                message: mountLabels.mountUnavailableAlertMessage
            )
            return
        }
        guard let session = activeBrowserSession,
              let ctx = clientContexts[ObjectIdentifier(session.client)] else {
            openChooserWindow(preferFinderDestination: true)
            return
        }
        fskitService.mountVolume(
            selection: ctx.selection,
            volumeName: session.volumeName,
            volumePassword: session.volumePassword,
            username: ctx.username,
            password: ctx.password,
            isGuest: ctx.isGuest,
            readOnly: session.isReadOnly,
            keepPasswordInKeychain: ctx.savePassword,
            revealInFinder: true
        )
        openMountedVolumesWindow()
    }

    /// Cleanly close all open AFP volumes, servers, and disconnect all clients on app quit
    /// without hopping back to `@MainActor` while waiting.
    func disconnectAll() {
        #if os(macOS)
        networkMonitor?.stop()
        networkMonitor = nil
        #endif
        stopDiscovery()
        fileSharingService.stop()
        printSharingService.stop()
        macIPGatewayService.stop()
        timeServerService.stop()
        netBootService.stop()
        retroProxyService.stopAll()
        routerService.stop()
        p2pService.stop()
        fskitService.stopAllManagedMounts()
        helperMonitor.disconnect()
        networkInspector.stopAll()
        resolverService.cancel()
        pingService.stop()
        packetMonitor.stop()
        connectTask?.cancel()
        connectTask = nil
        openVolumeTask?.cancel()
        openVolumeTask = nil
        printerStatusTask?.cancel()
        printerStatusTask = nil
        printJobTask?.cancel()
        printJobTask = nil

        // Capture Sendable actor handles before clearing UI state so detached shutdown never deadlocks @MainActor
        var uniqueVolumes: [(AFPClient, UInt16)] = []
        var seenKeys: Set<String> = []
        for session in browserSessions {
            let key = "\(ObjectIdentifier(session.client)):\(session.volumeID)"
            if seenKeys.insert(key).inserted {
                uniqueVolumes.append((session.client, session.volumeID))
            }
        }
        let clientsToClose = Array(managedClients.values)

        for task in clientEventTasks.values {
            task.cancel()
        }
        clientEventTasks = [:]
        clientNoticeStates = [:]
        for d in diskImageSessions {
            d.close()
        }
        diskImageSessions = []
        browserSessions = []
        getInfoWindows = []
        connectionInfoWindows = []
        volumeSelectState = nil
        loginServer = nil
        managedClients = [:]
        clientContexts = [:]
        _focusedSession = nil
        _focusedGetInfo = nil
        _focusedWindow = nil
        fileClipboard = nil
        activeDrag = nil

        guard !uniqueVolumes.isEmpty || !clientsToClose.isEmpty else { return }

        let group = DispatchGroup()
        group.enter()
        Task.detached(priority: .userInitiated) {
            for (client, volumeID) in uniqueVolumes {
                try? await client.closeVolume(volumeID)
            }
            for client in clientsToClose {
                await client.disconnect()
            }
            group.leave()
        }
        _ = group.wait(timeout: .now() + 1.5)
    }

}
