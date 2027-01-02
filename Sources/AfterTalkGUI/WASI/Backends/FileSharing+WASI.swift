// FileSharing+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly backend for `FileSharingService` hosting real
// `AFPServerCore` over EtherTalk Phase 2 (`wasm0`) and virtual TCP/IP DSI
// (`10.0.2.1:548`) with in-memory (`memory://`) and File System Access
// (`fsa://`) volumes.

#if os(WASI)

import Foundation
import AFPProtocol
import AFPServer
import AppleTalkCore
import AppleTalkP2P
import Shared
import ClassicMacArchives

// MARK: - FileSharingService WASI Backend

extension FileSharingService {
    func validateSharedFolderPath(_ path: String) -> Bool {
        if path == WASIVirtualEnvironment.sharedVolumePath || path.hasPrefix("memory://") {
            return WASIVirtualEnvironment.shared.primaryVolume != nil
        }
        if path.hasPrefix("fsa://") {
            return WASIFSAccessBridge.shared.hasHandle(path)
        }
        if path.hasPrefix("/") {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
        return false
    }

    func isDiskImageFilePath(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        return HFSVolume.isDiskImageFilename(path)
    }

    func probeDiskImageVolumeName(at path: String) -> Result<String, any Error> {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let parsed = try HFSVolume.parse(data)
            return .success(parsed.volumeName)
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
        let access = vol.access(allowGuest: guestAllowed, serverReadOnly: effectiveReadOnly)
        if vol.isDiskImage {
            errorMessage = "Serving disk images over AppleShare is available in the desktop app."
            return vid
        }
        if vol.isRemoteAFP {
            errorMessage = "Bridging remote AFP-over-TCP volumes is available in the desktop app."
            return vid
        }
        if vol.path.hasPrefix("fsa://") {
            let fsaVol = WASIFSAccessVolume(
                name: vol.name,
                volumeID: vid,
                handleID: vol.path,
                readOnly: effectiveReadOnly
            )
            await core.addVolume(fsaVol, access: access)
            return vid
        }
        if (vol.path == WASIVirtualEnvironment.sharedVolumePath || vol.path.hasPrefix("memory://")),
           let primaryVol = WASIVirtualEnvironment.shared.primaryVolume {
            primaryVol.updateVolumeMetadata(name: vol.name, isReadOnly: effectiveReadOnly)
            await core.addVolume(primaryVol, access: access)
            return primaryVol.volumeID
        }
        if vol.path.hasPrefix("/") {
            let vfsVol = WASIVFSVolume(
                name: vol.name,
                volumeID: vid,
                rootPath: vol.path,
                isReadOnly: effectiveReadOnly
            )
            await core.addVolume(vfsVol, access: access)
            return vid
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
        _ = networks

        var serverVolumes: [any AFPServerVolume] = []
        var volumeAccess: [UInt16: AFPVolumeAccess] = [:]
        var volMetaByID: [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)] = [:]
        var assignedIDs: [UUID: UInt16] = [:]
        var nextVolID: UInt16 = 2

        for vol in volumes {
            let effectiveRO = effectiveReadOnly(for: vol)
            if vol.isDiskImage {
                errorMessage = "Serving disk images over AppleShare is available in the desktop app."
                return
            }
            if vol.isRemoteAFP {
                errorMessage = "Bridging remote AFP-over-TCP volumes is available in the desktop app."
                return
            }
            guard validateSharedFolderPath(vol.path) else {
                errorMessage = "Folder is no longer accessible: \(vol.path)"
                return
            }
            if (vol.path == WASIVirtualEnvironment.sharedVolumePath || vol.path.hasPrefix("memory://")),
               let primaryVol = WASIVirtualEnvironment.shared.primaryVolume {
                let vid = primaryVol.volumeID
                // The volume outlives the server, so it still has the settings of the last start.
                primaryVol.updateVolumeMetadata(name: vol.name, isReadOnly: effectiveRO)
                serverVolumes.append(primaryVol)
                volumeAccess[vid] = access(for: vol)
                volMetaByID[vid] = (vol.name, vol.p2pAudience, effectiveRO)
                assignedIDs[vol.id] = vid
            } else if vol.path.hasPrefix("fsa://") {
                let vid = nextVolID
                nextVolID += 1
                let fsaVol = WASIFSAccessVolume(
                    name: vol.name,
                    volumeID: vid,
                    handleID: vol.path,
                    readOnly: effectiveRO
                )
                serverVolumes.append(fsaVol)
                volumeAccess[vid] = access(for: vol)
                volMetaByID[vid] = (vol.name, vol.p2pAudience, effectiveRO)
                assignedIDs[vol.id] = vid
            } else if vol.path.hasPrefix("/") {
                let vid = nextVolID
                nextVolID += 1
                let vfsVol = WASIVFSVolume(
                    name: vol.name,
                    volumeID: vid,
                    rootPath: vol.path,
                    isReadOnly: effectiveRO
                )
                serverVolumes.append(vfsVol)
                volumeAccess[vid] = access(for: vol)
                volMetaByID[vid] = (vol.name, vol.p2pAudience, effectiveRO)
                assignedIDs[vol.id] = vid
            }
        }

        guard !serverVolumes.isEmpty else {
            errorMessage = "Add at least one folder to share before starting AppleShare."
            return
        }

        liveVolumeIDs = assignedIDs
        liveVolumeMeta.reset(volMetaByID)
        if !allowEphemeralPort { autoStart = true }
        persistConfig()
        isStarting = true
        statusMessage = "Starting \"\(name)\" on wasm0..."

        let tcpEnabled = enableTCP && WASIVirtualEnvironment.isVirtualLANMode
        let tcpPortValue: UInt16 = parsedTCPPort > 0 ? parsedTCPPort : 548

        runner.start { [self] run in
            let environment = WASIVirtualEnvironment.shared
            let nodeAddr = try await WASIVirtualEnvironment.node.start()
            let sock = try await environment.openServerSocket()
            run.onStop {
                sock.closeNow()
                await environment.serverEnded(on: sock)
            }

            var afpConfig = AFPServerConfig(
                serverName: name,
                interface: "wasm0",
                localNode: nodeAddr.node,
                network: nodeAddr.network,
                supportedUAMs: AFPServerUAM.allNames,
                allowGuest: allowGuest,
                users: users
            )
            afpConfig.machineType = "Macintosh"
            afpConfig.enableAppleTalk = true
            afpConfig.enableTCP = tcpEnabled
            afpConfig.tcpPort = tcpPortValue
            if tcpEnabled {
                afpConfig.advertisedTCPAddresses = ["10.0.2.1"]
            }
            afpConfig.loginMessage = loginMessage
            afpConfig.volumeAccess = volumeAccess
            if let mgr = p2pManagerProvider?() {
                let metaRegistry = liveVolumeMeta
                afpConfig.dynamicAccessResolver = mgr.makeAFPAccessResolver { vid in
                    metaRegistry.lookup(volumeID: vid)
                }
                mgr.addPeerChecks(to: &afpConfig)
            }

            let core = try await AFPServerCore(
                config: afpConfig,
                volumes: serverVolumes,
                ioFactory: { sock }
            )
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
            environment.syncActiveServerCore(core, serverName: name)
            startedAt = Date()
            self.networks = [AppleTalkServedNetwork(interface: "wasm0", address: sock.boundAddress)]
            try? sock.registerNBPName(object: name, type: "AFPServer", zone: "*")

            // The user can have changed the shares since `serverVolumes` was made.
            await applyWaitingVolumeChanges(to: core)
            try run.checkWanted()

            // `start` returns when the server has ended.
            let serving = Task { try await core.start() }
            run.onStop { serving.cancel() }
            guard await core.waitUntilListening() else { return try await serving.value }
            await applyWaitingVolumeChanges(to: core)
            try run.checkWanted()
            isStarting = false
            isRunning = true
            statusMessage = "Sharing \"\(name)\" on wasm0"
            environment.markServerRunning(true)
            if tcpEnabled {
                let (dsiOk, slpOk) = await environment.startVirtualTCPServices(
                    core: core,
                    serverName: name,
                    tcpPort: tcpPortValue,
                    usesSLP: enableSLP
                )
                try run.checkWanted()
                if dsiOk {
                    boundTCPAddress = tcpPortValue == 548 ? "10.0.2.1" : "10.0.2.1:\(tcpPortValue)"
                    boundTCPPort = tcpPortValue
                    statusMessage += " & TCP/IP (\(boundTCPAddress))"
                }
                slpActive = slpOk
            }
            try await serving.value
        } ended: { [self] error in
            showEnded(error)
        }
    }
}

#endif
