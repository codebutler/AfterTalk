// FileSharing+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `FileSharingService` (matched by `WASI/Backends/FileSharing+WASI.swift`).

#if !os(WASI)

import Foundation
import AFPProtocol
import AFPServer
import AppleTalkCore
import Logging
import AppleTalkP2P

// MARK: - FileSharingService Native Backend

extension FileSharingService {
    func validateSharedFolderPath(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    func isDiskImageFilePath(_ path: String) -> Bool {
        AFPVolumeFactory.isDiskImageFile(at: path)
    }

    func probeDiskImageVolumeName(at path: String) -> Result<String, any Error> {
        do {
            let probed = try AFPVolumeFactory.probeDiskImage(at: path)
            return .success(probed.volumeName)
        } catch {
            return .failure(error)
        }
    }

    func attachLocalFilesystemVolume(
        core: AFPServerCore,
        vol: SharedVolumeConfig,
        vid: UInt16,
        effectiveReadOnly: Bool,
        guestAllowed: Bool
    ) async -> UInt16 {
        do {
            let share = try AFPVolumeFactory.makeShare(
                from: vol,
                volumeID: vid,
                allowGuest: guestAllowed,
                serverReadOnly: effectiveReadOnly,
                remotePassword: resolveProxyPassword(for: vol)
            )
            await core.addVolume(share.volume, access: share.access)
        } catch {
            errorMessage = PlatinumForm.friendlyError(error)
        }
        return vid
    }

    func startServer(
        on networks: AppleTalkNetworks,
        parsedTCPPort: UInt16,
        users: [AFPServerUser],
        name: String,
        allowEphemeralPort: Bool
    ) {
        var serverVolumes: [any AFPServerVolume] = []
        var volumeAccess: [UInt16: AFPVolumeAccess] = [:]
        var volMetaByID: [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)] = [:]
        var assignedIDs: [UUID: UInt16] = [:]
        var nextVolID: UInt16 = 1
        missingFolders = volumes.filter {
            $0.kind == .folder && !validateSharedFolderPath(($0.path as NSString).expandingTildeInPath)
        }.map(\.name)
        unopenedVolumes = []
        for vol in volumes {
            let effectiveRO = effectiveReadOnly(for: vol)
            do {
                let share = try AFPVolumeFactory.makeShare(
                    from: vol,
                    volumeID: nextVolID,
                    allowGuest: allowGuest,
                    serverReadOnly: effectiveRO,
                    requiresFolder: false,
                    remotePassword: resolveProxyPassword(for: vol)
                )
                serverVolumes.append(share.volume)
                volumeAccess[nextVolID] = share.access
            } catch {
                // The others are still shared.
                unopenedVolumes.append(vol.name)
                continue
            }
            volMetaByID[nextVolID] = (vol.name, vol.p2pAudience, effectiveRO)
            assignedIDs[vol.id] = nextVolID
            nextVolID += 1
        }
        liveVolumeIDs = assignedIDs
        liveVolumeMeta.reset(volMetaByID)

        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()

        var config = AFPServerConfig.build(
            serverName: name,
            enableAppleTalk: true,
            enableTCP: enableTCP,
            tcpHost: tcpHost,
            tcpPort: parsedTCPPort,
            enableBonjour: enableBonjour,
            enableSLP: enableSLP,
            slpPort: slpPort,
            machineType: machineType,
            allowGuest: allowGuest,
            users: users,
            allowChangePassword: allowChangePassword,
            savePassword: { [weak self] username, password in try await self?.saveChangedPassword(password, of: username) },
            minimumPasswordLength: minimumPasswordLength,
            disallowSamePassword: disallowSamePassword,
            loginMessage: loginMessage,
            volumeAccess: volumeAccess,
            volumeStateDirectory: AFPVolumeStateStore.defaultDirectory
        )
        if let mgr = p2pManagerProvider?() {
            let metaRegistry = liveVolumeMeta
            config.dynamicAccessResolver = mgr.makeAFPAccessResolver { vid in metaRegistry.lookup(volumeID: vid) }
            mgr.addPeerChecks(to: &config)
        }

        isStarting = true
        statusMessage = "Starting \"\(name)\"..."

        let tcpEnabled = enableTCP
        runner.start { [self] run in
            let core = try await AFPServerCore(config: config, volumes: serverVolumes, networks: networks)
            run.onStop { await core.stop() }
            await core.setSessionObserver { [weak self, weak core] _ in
                Task { @MainActor [weak self, weak core] in
                    guard let sessions = await core?.sessions(), let self, run.isWanted else { return }
                    self.connectedSessions = sessions
                    self.connectedClients = sessions.count
                }
            }
            try run.checkWanted()
            serverCore = core
            onServerStateChanged?(core)
            startedAt = Date()

            // The user can have changed the shares since `serverVolumes` was made.
            await applyWaitingVolumeChanges(to: core)
            try run.checkWanted()

            // `start` returns when the server has ended.
            let serving = Task { try await core.start() }
            run.onStop { serving.cancel() }
            guard await core.waitUntilListening() else { return try await serving.value }
            let slp = await core.isSLPActive
            let actualPort = tcpEnabled ? (await core.boundTCPPort ?? parsedTCPPort) : 0
            let served = await core.servedNetworks()
            await applyWaitingVolumeChanges(to: core)
            try run.checkWanted()
            isStarting = false
            isRunning = true
            slpActive = slp
            boundTCPPort = actualPort
            if tcpEnabled {
                let host = DSINetworkAddressHelper.localIPv4Addresses().first ?? "127.0.0.1"
                boundTCPAddress = actualPort == 548 ? host : "\(host):\(actualPort)"
            }
            showNetworks(served)
            let watching = Task {
                await run.poll { await core.servedNetworks() } show: { self.showNetworks($0) }
            }
            run.onStop { watching.cancel() }
            defer { watching.cancel() }
            try await serving.value
        } ended: { [self] error in
            showEnded(error)
        }
    }
}

#endif
