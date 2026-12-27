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
        loginProbeTask?.cancel()
        loginProbeTask = nil
        changePasswordTask?.cancel()
        changePasswordTask = nil
        if let stale = pendingPasswordChangeClient {
            pendingPasswordChangeClient = nil
            Task { await stale.disconnect() }
        }
        connectionError = ""
        loginStatusNote = ""
        loginServerSupportsChangePassword = false
        showChangePasswordModal = false
        changePasswordOld = ""
        changePasswordNew = ""
        changePasswordVerify = ""
        changePasswordError = ""
        changePasswordPromptNote = ""
        isChangingPassword = false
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
        probeLoginServerCapabilities(for: selection)
    }

    func cancelLogin() {
        loginProbeTask?.cancel()
        loginProbeTask = nil
        changePasswordTask?.cancel()
        changePasswordTask = nil
        if let stale = pendingPasswordChangeClient {
            pendingPasswordChangeClient = nil
            Task { await stale.disconnect() }
        }
        connectTask?.cancel()
        connectTask = nil
        isConnecting = false
        isChangingPassword = false
        showChangePasswordModal = false
        loginServerSupportsChangePassword = false
        changePasswordOld = ""
        changePasswordNew = ""
        changePasswordVerify = ""
        changePasswordError = ""
        changePasswordPromptNote = ""
        loginStatusNote = ""
        loginServer = nil
        password = ""
        pendingVolumePassword = ""
        connectionError = ""
        preferFinderDestinationOnNextConnect = false
        if isChooserBodyVisible {
            startBonjourDiscovery()
            if appleTalkBrowsingMode == 1 && !isDiscovering {
                startDiscovery()
            }
        }
    }

    /// Construct the appropriate `AFPTransport` for `selection` honoring XPC helper settings.
    private func makeAFPTransport(for selection: ServerSelection) -> any AFPTransport {
        #if os(WASI)
        if let virtualTransport = WASIVirtualEnvironment.shared.makeTransport(for: selection) {
            return virtualTransport
        }
        return AppleTalkTransport(
            interface: "wasm0",
            serverSLS: AppleTalkAddress(network: 65280, node: 42, socket: 250),
            localNode: 0,
            ioFactory: { @Sendable () -> any AppleTalkDatagramIO in
                LocalAppleTalkService()
            }
        )
        #else
        let localNode = parsedGlobalLocalNode
        let useXPC: Bool = {
            switch selection.transport {
            case .etherTalk(let iface, _): return shouldUseHelper(forInterface: iface)
            case .ltoUDP, .tashTalk, .aurp: return false
            case .tcp: return shouldUseHelper(forInterface: nil)
            }
        }()
        switch selection.transport {
        case .etherTalk(let interface, let address):
            return AppleTalkTransport(
                interface: interface,
                serverSLS: address,
                localNode: localNode,
                ioFactory: { @Sendable () -> any AppleTalkDatagramIO in
                    #if os(macOS)
                    if useXPC { return XPCDDPDatagramIO() }
                    #endif
                    return LocalAppleTalkService()
                }
            )
        case .ltoUDP(let group, let port, let address):
            return AppleTalkTransport(
                interface: LToUDPConstants.interfaceString(group: group, port: port),
                serverSLS: address,
                localNode: localNode,
                ioFactory: { @Sendable () -> any AppleTalkDatagramIO in
                    LToUDPService(group: group, port: port)
                }
            )
        case .tashTalk(let device, let address):
            return AppleTalkTransport(
                interface: TashTalkConstants.interfaceString(device: device),
                serverSLS: address,
                localNode: localNode,
                ioFactory: { @Sendable () -> any AppleTalkDatagramIO in
                    TashTalkService(devicePath: device)
                }
            )
        case .aurp(let peerHost, let peerPort, let localPort, let address):
            return AppleTalkTransport(
                interface: AURPConstants.interfaceString(
                    peerHost: peerHost,
                    peerPort: peerPort,
                    localPort: localPort
                ),
                serverSLS: address,
                localNode: localNode,
                ioFactory: { @Sendable () -> any AppleTalkDatagramIO in
                    AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                }
            )
        case .tcp(let host, let port):
            #if os(macOS)
            return useXPC
                ? DSITransport(frameTransport: XPCDSIFrameTransport(host: host, port: port))
                : DSITransport(host: host, port: port)
            #else
            return DSITransport(host: host, port: port)
            #endif
        }
        #endif
    }

    /// Lightweight `FPGetSrvrInfo` (`GetStatus`) probe when `LoginScreen` opens so the classic
    /// AppleShare Chooser "Change Password..." button appears whenever the server advertises
    /// `SupportsChgPwd` (`0x0002`, *Inside AppleTalk* p. 13-95 / `ASIP 6.2.0 @ 1006ff9c`).
    private func probeLoginServerCapabilities(for selection: ServerSelection) {
        loginProbeTask?.cancel()
        let transport = makeAFPTransport(for: selection)
        let targetName = selection.name
        let targetSubtitle = selection.subtitle
        loginProbeTask = Task { @MainActor [weak self] in
            do {
                try await transport.connect()
                let statusData = try await transport.getServerStatus()
                await transport.disconnect()
                guard !Task.isCancelled, let self else { return }
                let info = try AFPServerInfo(data: statusData)
                if let current = self.loginServer,
                   current.name == targetName,
                   current.subtitle == targetSubtitle {
                    self.loginServerSupportsChangePassword = info.serverFlags.contains(.supportsChangeablePasswords)
                }
            } catch {
                await transport.disconnect()
            }
        }
    }

    /// Open the Classic Mac OS 9 Platinum "Change Password" modal dialog over `LoginScreen`.
    func openChangePasswordDialog(forcedReason: String = "") {
        changePasswordTask?.cancel()
        changePasswordTask = nil
        changePasswordOld = password
        changePasswordNew = ""
        changePasswordVerify = ""
        changePasswordError = ""
        changePasswordPromptNote = forcedReason
        isChangingPassword = false
        showChangePasswordModal = true
        SetWindowFocus.now(AfterTalkWindowID.changePassword)
    }

    /// Dismiss the "Change Password" modal and clear sensitive buffers.
    func cancelChangePassword() {
        changePasswordTask?.cancel()
        changePasswordTask = nil
        if let pending = pendingPasswordChangeClient {
            pendingPasswordChangeClient = nil
            Task { await pending.disconnect() }
        }
        changePasswordOld = ""
        changePasswordNew = ""
        changePasswordVerify = ""
        changePasswordError = ""
        changePasswordPromptNote = ""
        isChangingPassword = false
        showChangePasswordModal = false
        if loginServer != nil {
            SetWindowFocus.now(AfterTalkWindowID.login)
        }
    }

    /// Execute AFP `FPChangePassword` (`0x24`) from the Platinum "Change Password" modal.
    func submitChangePassword() {
        guard let selection = loginServer else { return }
        let currentUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !currentUsername.isEmpty else {
            changePasswordError = "Enter your user name before changing your password."
            return
        }
        guard !changePasswordNew.isEmpty else {
            changePasswordError = "Enter a new password."
            return
        }
        guard changePasswordNew == changePasswordVerify else {
            changePasswordError = "The new passwords do not match."
            return
        }

        changePasswordTask?.cancel()
        isChangingPassword = true
        changePasswordError = ""

        let oldPwd = changePasswordOld
        let newPwd = changePasswordNew
        let currentSavePassword = savePassword
        let existingClient = pendingPasswordChangeClient
        let isForcedFlow = existingClient != nil

        changePasswordTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var temporaryClient: AFPClient?
            do {
                let client: AFPClient
                if let existing = existingClient {
                    client = existing
                } else {
                    let transport = self.makeAFPTransport(for: selection)
                    let created = AFPClient(transport: transport)
                    temporaryClient = created
                    try await created.connect()
                    try Task.checkCancellation()
                    do {
                        try await created.login(username: currentUsername, password: oldPwd)
                    } catch let err as AFPError {
                        guard await created.requiresPasswordChange else { throw err }
                    }
                    try Task.checkCancellation()
                    client = created
                }

                try await client.changePassword(
                    username: currentUsername,
                    oldPassword: oldPwd,
                    newPassword: newPwd
                )
                try Task.checkCancellation()

                // Success: update LoginScreen password field & clear modal buffers
                self.password = newPwd
                self.changePasswordOld = ""
                self.changePasswordNew = ""
                self.changePasswordVerify = ""
                self.changePasswordError = ""
                self.changePasswordPromptNote = ""
                self.isChangingPassword = false
                self.showChangePasswordModal = false

                if isForcedFlow {
                    self.pendingPasswordChangeClient = nil
                    try await self.finishAuthenticatedLogin(
                        client: client,
                        selection: selection,
                        username: currentUsername,
                        password: newPwd,
                        isGuest: false,
                        savePassword: currentSavePassword
                    )
                } else {
                    await client.disconnect()
                    self.loginStatusNote = "Password changed. Click Connect to sign in."
                    SetWindowFocus.now(AfterTalkWindowID.login)
                }
            } catch is CancellationError {
                if let tmp = temporaryClient {
                    await tmp.disconnect()
                }
                self.isChangingPassword = false
            } catch {
                if let tmp = temporaryClient {
                    await tmp.disconnect()
                }
                self.isChangingPassword = false
                self.changePasswordError = Self.friendlyChangePasswordError(error)
            }
        }
    }

    private static func friendlyChangePasswordError(_ error: any Error) -> String {
        if let afp = error as? AFPError, let code = afp.resultCode {
            switch AFPResultCode(rawValue: code) {
            case .userNotAuth:
                return "Your current password is incorrect."
            case .pwdSameErr:
                return "Your new password must be different from your old password."
            case .pwdTooShortErr:
                return "Your new password is too short for this server."
            case .accessDenied:
                return "You are not allowed to change your password on this server."
            case .callNotSupported:
                return "This server does not support changing passwords."
            case .badUAM:
                return "This server does not support password changes with its authentication method."
            default:
                break
            }
        }
        return error.localizedDescription
    }

    func connectToServer(_ selection: ServerSelection) {
        loginProbeTask?.cancel()
        loginProbeTask = nil
        connectTask?.cancel()
        isConnecting = true
        connectionError = ""
        loginStatusNote = ""
        showErrorAlert = false
        connectingServerName = selection.name

        let currentLoginMode = loginMode
        let currentUsername = username
        let currentPassword = password
        let currentSavePassword = savePassword

        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var createdClient: AFPClient?
            do {
                let transport = self.makeAFPTransport(for: selection)
                let client = AFPClient(transport: transport)
                createdClient = client
                try await client.connect()
                try Task.checkCancellation()

                if currentLoginMode == 0 {
                    try await client.loginGuest()
                } else {
                    do {
                        try await client.login(username: currentUsername, password: currentPassword)
                    } catch let err as AFPError {
                        // AFP 2.1 p. 9 / AppleShare 3.8.8 PACK -4096 @ 0x0c62:
                        // -5041/-5042/-5045 keep the session open for immediate FPChangePassword.
                        if await client.requiresPasswordChange {
                            let reason: String
                            switch err.resultCode.flatMap(AFPResultCode.init(rawValue:)) {
                            case .pwdExpiredErr:
                                reason = "Your password has expired and must be changed."
                            case .pwdTooShortErr:
                                reason = "Your password is too short and must be changed."
                            default:
                                reason = "You must change your password before connecting."
                            }
                            self.pendingPasswordChangeClient = client
                            self.loginServerSupportsChangePassword = true
                            self.isConnecting = false
                            self.openChangePasswordDialog(forcedReason: reason)
                            return
                        }
                        throw err
                    }
                }
                try Task.checkCancellation()

                try await self.finishAuthenticatedLogin(
                    client: client,
                    selection: selection,
                    username: currentUsername,
                    password: currentPassword,
                    isGuest: currentLoginMode == 0,
                    savePassword: currentSavePassword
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

    private func finishAuthenticatedLogin(
        client: AFPClient,
        selection: ServerSelection,
        username currentUsername: String,
        password currentPassword: String,
        isGuest: Bool,
        savePassword currentSavePassword: Bool
    ) async throws {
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
            isGuest: isGuest,
            savePassword: currentSavePassword
        )
        startListeningForServerEvents(
            client: client,
            serverName: resolvedServerName,
            machineType: machineType,
            afpVersionString: afpVersionStr
        )
        loginServer = nil
        loginServerSupportsChangePassword = false
        loginStatusNote = ""
        volumeSelectState = VolumeSelectState(
            client: client,
            serverName: resolvedServerName,
            machineType: machineType,
            selection: selection,
            username: currentUsername,
            password: currentPassword,
            isGuest: isGuest,
            savePassword: currentSavePassword,
            volumes: vols,
            selectedVolumeIndex: preselectedIdx,
            volumePassword: pendingVolumePassword,
            openDestination: defaultDest,
            openReadOnly: defaultReadOnly
        )
        SetWindowFocus.now(AfterTalkWindowID.volumeSelect)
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
        fileSharingService.stop(persistStop: false)
        printSharingService.stop(persistStop: false)
        macIPGatewayService.stop(persistStop: false)
        timeServerService.stop(persistStop: false)
        netBootService.stop(persistStop: false)
        arapService.stop(persistStop: false)
        retroProxyService.stopAll(persistStop: false)
        routerService.stop(persistStop: false)
        p2pService.stop(persistStop: false)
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

        #if os(WASI)
        Task {
            for (client, volumeID) in uniqueVolumes {
                try? await client.closeVolume(volumeID)
            }
            for client in clientsToClose {
                await client.disconnect()
            }
        }
        #else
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
        #endif
    }

}
