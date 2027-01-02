// AppState+Connections.swift
// AfterTalkGUI
//
// AFP login, session lifecycle, volume opening, Finder mounting, and disconnect flows.

import Foundation
import SwiftImGui
import AfterTalkChat
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import AppleTalkP2P
import ClassicMacArchives
import PAPProtocol
import Shared

extension AppState: LoginHost {
    // MARK: - Connection Flow

    func connectSLPServer(_ server: SLPAFPServer) {
        guard server.hasCompatibleUAM else { return }
        let selection = ServerSelection(
            name: server.displayName,
            transport: .tcp(host: server.host, port: server.port)
        )
        login.begin(for: selection)
    }

    func connectBonjourServer(_ server: BonjourAFPServer) {
        guard server.hasCompatibleUAM else { return }
        if let host = server.resolvedHost, !host.isEmpty {
            let selection = ServerSelection(
                name: server.displayName,
                transport: .tcp(host: host, port: server.port),
                bonjourName: server.serviceName
            )
            login.begin(for: selection)
            return
        }

        // User clicked before initial resolution finished; resolve on demand.
        login.begin(name: server.displayName, bonjourName: server.serviceName) { [weak self] in
            await self?.discovery.bonjour.resolveEndpoint(for: server.id)
        }
    }

    func savedLogin(for selection: ServerSelection) -> SavedLogin? {
        savedServerStore.servers
            .first { matchesSavedServer($0, selection: selection) }
            .map(savedLogin(of:))
    }

    func loginWillBegin(for selection: ServerSelection) {
        // Files dropped on one Mac in the Network Map must not go to another.
        if let pending = networkMapState.pendingAFPDropAfterConnect {
            networkMapState.pendingAFPDropAfterConnect = pending.following(loginTo: selection)
        }
        pendingLogin = selection
        updatePausedTunnels()
    }

    func loginDidCancel() {
        preferFinderDestinationOnNextConnect = false
        networkMapState.pendingAFPDropAfterConnect = nil
        pendingLogin = nil
        updatePausedTunnels()
        if isChooserBodyVisible {
            startBonjourDiscovery()
            if !discovery.nbp.isBrowsing {
                startDiscovery()
            }
        }
    }

    /// Construct the appropriate `AFPTransport` for `selection` honoring XPC helper settings.
    func makeAFPTransport(for selection: ServerSelection) throws -> any AFPTransport {
        try links.checkIsOn(selection.transport)
        let useXPC: Bool = {
            switch selection.transport {
            case .etherTalk(let iface, _): return shouldUseHelper(forInterface: iface)
            case .ltoUDP, .tashTalk, .aurp: return false
            case .tcp: return shouldUseHelper(forInterface: nil)
            }
        }()
        return try PlatformBridge.makeAFPTransport(
            for: selection,
            localNode: links.localNodeNumber,
            useXPC: useXPC
        )
    }

    /// Show the server's volumes, keeping the name and password for opening them.
    func loginDidSucceed(_ login: AuthenticatedLogin) async throws {
        let client = login.client
        let selection = login.selection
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
            matchesSavedServer(s, selection: selection.named(resolvedServerName))
        })

        var preselectedIdx: Int32 = 0
        if let saved = matchingSaved, !saved.lastVolume.isEmpty,
           let idx = vols.firstIndex(where: { $0.name == saved.lastVolume }) {
            preselectedIdx = Int32(idx)
        }

        let defaultDest: Int32
        let canMount = fskitService.canMount(selection.transport)
        if preferFinderDestinationOnNextConnect && canMount {
            defaultDest = 1
        } else if let saved = matchingSaved, saved.preferredOpenInFinder && canMount {
            defaultDest = 1
        } else {
            defaultDest = 0
        }
        let defaultReadOnly = matchingSaved?.preferredReadOnly ?? false
        preferFinderDestinationOnNextConnect = false

        // If another VolumeSelect window was open and unused, clean it up first
        if let oldVolSelect = volumeSelectState {
            volumeSelectState = nil
            releaseClientIfUnused(oldVolSelect.client)
        }

        managedClients[ObjectIdentifier(client)] = client
        clientContexts[ObjectIdentifier(client)] = ClientConnectionContext(
            selection: selection,
            username: login.username,
            password: login.password,
            isGuest: login.isGuest,
            savePassword: login.savePassword
        )
        pendingLogin = nil
        startListeningForServerEvents(
            client: client,
            serverName: resolvedServerName,
            machineType: machineType,
            afpVersionString: afpVersionStr
        )
        volumeSelectState = VolumeSelectState(
            client: client,
            serverName: resolvedServerName,
            machineType: machineType,
            selection: selection,
            username: login.username,
            password: login.password,
            isGuest: login.isGuest,
            savePassword: login.savePassword,
            volumes: vols,
            selectedVolumeIndex: preselectedIdx,
            volumePassword: login.volumePassword,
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
            consumePendingNetworkMapAFPDropIfMatching(session: existing)
            if !keepDialogOpen {
                volumeSelectState = nil
            }
            return
        }

        let earlier = openVolumeTask
        earlier?.cancel()
        openVolumeGeneration &+= 1
        let myOpenGen = openVolumeGeneration
        vs.isLoadingVolumes = true
        vs.error = ""
        let client = vs.client
        let serverName = vs.serverName
        let selection = vs.selection
        let requestedReadOnly = vs.openReadOnly

        openVolumeTask = Task { @MainActor [weak self] in
            // It may still close the volume it opened, which has the same ID when it is this one.
            await earlier?.value
            guard let self else { return }
            var openedVolumeID: UInt16?
            do {
                let volumeID = try await client.openVolume(name: volName, password: volPass)
                openedVolumeID = volumeID
                guard !Task.isCancelled, self.openVolumeGeneration == myOpenGen, self.volumeSelectState === vs else {
                    throw CancellationError()
                }
                let session = BrowserSession(
                    client: client,
                    volumeID: volumeID,
                    volumeName: volName,
                    serverName: serverName,
                    serverAddress: selection.transport.localAppleTalkAddress,
                    ownsVolume: true,
                    volumePassword: volPass,
                    isReadOnly: requestedReadOnly
                )
                session.onError = { [weak self] message in
                    self?.showError(title: "The operation could not be completed.", message: message)
                }
                try await session.loadDirectory()
                guard !Task.isCancelled, self.openVolumeGeneration == myOpenGen, self.volumeSelectState === vs else {
                    throw CancellationError()
                }
                self.browserSessions.append(session)
                self.syncReadOnlyFlag(of: client)
                self.consumePendingNetworkMapAFPDropIfMatching(session: session)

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
                    self.login.clearPasswords()
                    vs.volumePassword = ""
                    self.volumeSelectState = nil
                } else {
                    vs.volumePassword = ""
                }
            } catch is CancellationError {
                if let openedVolumeID { await closeVolumeIfUnused(openedVolumeID, of: client) }
            } catch {
                if let openedVolumeID { await closeVolumeIfUnused(openedVolumeID, of: client) }
                if self.openVolumeGeneration == myOpenGen {
                    vs.error = error.localizedDescription
                    self.showError(title: "The volume \"\(volName)\" could not be opened.", message: error.localizedDescription)
                }
            }
            if self.openVolumeGeneration == myOpenGen {
                vs.isLoadingVolumes = false
            }
        }
    }

    func dismissVolumeSelect() {
        openVolumeGeneration &+= 1
        openVolumeTask?.cancel()
        openVolumeTask = nil
        if let vs = volumeSelectState {
            let client = vs.client
            vs.volumePassword = ""
            volumeSelectState = nil
            releaseClientIfUnused(client)
        }
        login.clearPasswords()
        networkMapState.pendingAFPDropAfterConnect = nil
    }

    /// Closes a volume that no window shows. A server gives the same ID each time a volume is opened on one
    /// connection (*Inside AppleTalk, 2nd Ed.*, Ch. 13, `FPOpenVol`), so closing it closes it for all windows.
    private func closeVolumeIfUnused(_ volumeID: UInt16, of client: AFPClient) async {
        let isInUse = (browserSessions.filter(\.isOpen) + closingSessions).contains {
            $0.client === client && $0.volumeID == volumeID
        }
        if !isInUse { try? await client.closeVolume(volumeID) }
    }

    func handleClosedSessions(_ closed: [BrowserSession]) {
        guard !closed.isEmpty else { return }
        if let prompt = closeDuringTransferPrompt, prompt.sessions.allSatisfy({ !$0.isOpen }) {
            closeDuringTransferPrompt = nil
        }
        for session in closed {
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
            // Other windows may be copying from this volume. The connection stays open until they are done.
            let copies = browserSessions.filter {
                $0 !== session && $0.isOpen && $0.transferSource?.client === session.client
                    && $0.transferSource?.volumeID == session.volumeID
            }.compactMap(\.transferTask)
            closingSessions.append(session)
            Task { @MainActor in
                for copy in copies { await copy.value }
                await session.close(closeVolume: false)
                self.closingSessions.removeAll { $0 === session }
                // The last window of a volume closes it, once nothing needs it any more.
                await self.closeVolumeIfUnused(session.volumeID, of: session.client)
                self.syncReadOnlyFlag(of: session.client)
                self.releaseClientIfUnused(session.client)
            }
        }
    }

    /// The client's read-only switch covers its whole connection, so it may be on only while every
    /// open window of that connection is read-only. `BrowserSession.refuseIfReadOnly` enforces the
    /// choice for each volume.
    private func syncReadOnlyFlag(of client: AFPClient) {
        let sessions = browserSessions.filter {
            $0.isOpen && ObjectIdentifier($0.client) == ObjectIdentifier(client)
        }
        guard !sessions.isEmpty else { return }
        let readOnly = sessions.allSatisfy(\.isReadOnly)
        Task { await client.setReadOnly(readOnly) }
    }

    private func releaseClientIfUnused(_ client: AFPClient) {
        let clientID = ObjectIdentifier(client)
        let usedByBrowser = browserSessions.contains {
            $0.isOpen && ObjectIdentifier($0.client) == clientID
        }
        let usedByVolumeSelect = volumeSelectState.map {
            ObjectIdentifier($0.client) == clientID
        } ?? false
        // A closed window may still be removing a file it did not finish.
        let usedByClosingWindow = closingSessions.contains { $0.client === client }
        if !usedByBrowser && !usedByVolumeSelect && !usedByClosingWindow {
            clientEventTasks.removeValue(forKey: clientID)?.cancel()
            clientNoticeStates.removeValue(forKey: clientID)
            managedClients.removeValue(forKey: clientID)
            clientContexts.removeValue(forKey: clientID)
            updatePausedTunnels()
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
            loggedInWith: vs.client,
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
        requestClose(browserSessions.filter {
            ObjectIdentifier($0.client) == clientID && $0.volumeID == volID
        })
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
            loggedInWith: session.client,
            readOnly: session.isReadOnly,
            keepPasswordInKeychain: ctx.savePassword,
            revealInFinder: true
        )
        openMountedVolumesWindow()
    }

    /// Cleanly close all open AFP volumes, servers, and disconnect all clients on app quit
    /// without hopping back to `@MainActor` while waiting.
    ///
    /// The result waits until all of it is done: the services have closed their ports and said goodbye to
    /// their clients, and the servers in use have been left.
    func disconnectAll() -> @MainActor () async -> Void {
        #if os(macOS)
        networkMonitor?.stop()
        networkMonitor = nil
        #endif
        discovery.stop()
        fileSharingService.stop(persistStop: false)
        printSharingService.stopAllPrintServices(persistStop: false)
        macIPGatewayService.stop(persistStop: false)
        timeServerService.stop(persistStop: false)
        chatRoomService.stop(persistStop: false)
        chatRoomService.leaveAllRooms()
        netBootService.stop(persistStop: false)
        arapService.stop(persistStop: false)
        retroProxyService.stopAll(persistStop: false)
        routerService.stop(persistStop: false)
        #if !os(WASI)
        let lobby = p2pService.manager?.lobby
        #endif
        p2pService.stop(persistStop: false)
        let mounts = fskitService.stopAllManagedMounts()
        let remoteScreens = [anaService.stopAll(), timbuktuService.stopAll()]
        helperMonitor.disconnect()
        networkInspector.stopAll()
        resolverService.cancel()
        pingService.stop()
        packetMonitor.stop()
        // An unfinished snapshot is removed, and the Mac is told that the session is over.
        let backups = Task { [manager = backupService.manager] in await manager.shutDown() }
        let servers = Task(operation: closeServers())
        // It saves what was said since the last time, which nobody else may have. So it doesn't wait for a slow
        // server. The browser has no Lobby.
        #if !os(WASI)
        let savedLobby = Task { await lobby?.stop() }
        #endif
        return { [p2pService] in
            await servers.value
            await backups.value
            await mounts.value
            for closing in remoteScreens { await closing.value }
            #if !os(WASI)
            await savedLobby.value
            #endif
            await ServiceRunner.waitUntilAllStopped()
            await p2pService.waitUntilStopped()
        }
    }

    /// Leaves the servers whose volumes are open here, and waits for it a moment.
    func disconnectServers() {
        PlatformBridge.drainShutdownCleanup(waitingUpTo: .seconds(6), closeServers())
    }

    /// Closes the windows of all servers. The result leaves the servers, after stopped copies have tidied up.
    private func closeServers() -> @Sendable () async -> Void {
        login.cancelConnecting()
        openVolumeTask?.cancel()
        openVolumeTask = nil
        chooserPrinters.cancelTasks()

        // Capture Sendable actor handles before clearing UI state so detached shutdown never deadlocks @MainActor
        var uniqueVolumes: [(AFPClient, UInt16)] = []
        var seenKeys: Set<String> = []
        // A cancelled copy removes the file it did not finish, which needs the volume and the connection.
        let transfers = (browserSessions + closingSessions).compactMap(\.transferWork)
        for transfer in transfers { transfer.cancel() }
        for session in browserSessions + closingSessions {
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
        login.close()
        managedClients = [:]
        clientContexts = [:]
        _focusedSession = nil
        _focusedGetInfo = nil
        _focusedWindow = nil
        fileClipboard = nil
        activeDrag = nil

        let volumesSnapshot = uniqueVolumes
        let clientsSnapshot = clientsToClose
        return {
            for transfer in transfers { _ = await transfer.result }
            for (client, volumeID) in volumesSnapshot {
                try? await client.closeVolume(volumeID)
            }
            for client in clientsSnapshot {
                await client.disconnect()
            }
        }
    }

}
