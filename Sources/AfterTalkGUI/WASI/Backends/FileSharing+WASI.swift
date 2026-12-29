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
        let access = AFPVolumeAccess(
            guestAllowed: guestAllowed,
            guestReadOnly: effectiveReadOnly || vol.isDiskImage,
            p2pAudience: vol.p2pAudience
        )
        if vol.isDiskImage, vol.path.hasPrefix("/"),
           let data = try? Data(contentsOf: URL(fileURLWithPath: vol.path)),
           let diskVol = try? DiskImageVolume(name: vol.name, volumeID: vid, imageData: data) {
            await core.addVolume(diskVol, access: access)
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

    func startNativeFileSharing(
        interfaceName: String,
        useAppleTalk: Bool,
        useXPC: Bool,
        parsedTCPPort: UInt16,
        users: [AFPServerUser],
        net: UInt16,
        node: UInt8,
        name: String,
        allowEphemeralPort: Bool
    ) {
        _ = (interfaceName, useAppleTalk, useXPC, net, node, allowEphemeralPort)

        var serverVolumes: [any AFPServerVolume] = []
        var volumeAccess: [UInt16: AFPVolumeAccess] = [:]
        var volMetaByID: [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)] = [:]
        var assignedIDs: [UUID: UInt16] = [:]
        var nextVolID: UInt16 = 2

        for vol in volumes {
            let effectiveRO = effectiveReadOnly(for: vol)
            if vol.isDiskImage, vol.path.hasPrefix("/") {
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: vol.path)),
                      let diskVol = try? DiskImageVolume(name: vol.name, volumeID: nextVolID, imageData: data) else {
                    errorMessage = "Disk image could not be opened: \(vol.path)"
                    return
                }
                let vid = nextVolID
                nextVolID += 1
                serverVolumes.append(diskVol)
                volumeAccess[vid] = AFPVolumeAccess(
                    guestAllowed: allowGuest,
                    guestReadOnly: true,
                    p2pAudience: vol.p2pAudience
                )
                volMetaByID[vid] = (vol.name, vol.p2pAudience, true)
                assignedIDs[vol.id] = vid
                continue
            }
            guard validateSharedFolderPath(vol.path) else {
                errorMessage = "Folder is no longer accessible: \(vol.path)"
                return
            }
            if (vol.path == WASIVirtualEnvironment.sharedVolumePath || vol.path.hasPrefix("memory://")),
               let primaryVol = WASIVirtualEnvironment.shared.primaryVolume {
                let vid = primaryVol.volumeID
                serverVolumes.append(primaryVol)
                volumeAccess[vid] = AFPVolumeAccess(
                    guestAllowed: allowGuest,
                    guestReadOnly: effectiveRO,
                    p2pAudience: vol.p2pAudience
                )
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
                volumeAccess[vid] = AFPVolumeAccess(
                    guestAllowed: allowGuest,
                    guestReadOnly: effectiveRO,
                    p2pAudience: vol.p2pAudience
                )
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
                volumeAccess[vid] = AFPVolumeAccess(
                    guestAllowed: allowGuest,
                    guestReadOnly: effectiveRO,
                    p2pAudience: vol.p2pAudience
                )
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
        isStarting = true
        statusMessage = "Starting \"\(name)\" on wasm0..."

        let tcpEnabled = enableTCP && WASIVirtualEnvironment.isVirtualLANMode
        let tcpPortValue: UInt16 = parsedTCPPort > 0 ? parsedTCPPort : 548

        serverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var boundSock: AppleTalkSocket?
            do {
                let nodeAddr = try await WASIVirtualEnvironment.node.start()
                let sock = try await WASIVirtualEnvironment.shared.openServerSocket()
                boundSock = sock

                var afpConfig = AFPServerConfig(
                    serverName: name,
                    interface: "wasm0",
                    localNode: nodeAddr.node,
                    network: nodeAddr.network,
                    supportedUAMs: AFPServerUAM.allNames,
                    allowGuest: self.allowGuest,
                    users: users
                )
                afpConfig.machineType = "Macintosh"
                afpConfig.enableAppleTalk = true
                afpConfig.enableTCP = tcpEnabled
                afpConfig.tcpPort = tcpPortValue
                if tcpEnabled {
                    afpConfig.advertisedTCPAddresses = ["10.0.2.1"]
                }
                afpConfig.loginMessage = self.loginMessage
                afpConfig.volumeAccess = volumeAccess

                let core = try await AFPServerCore(
                    config: afpConfig,
                    volumes: serverVolumes,
                    ioFactory: { sock }
                )
                await core.setSessionObserver { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, let activeCore = self.serverCore else { return }
                        let sessions = await activeCore.sessions()
                        self.connectedSessions = sessions
                        self.connectedClients = sessions.count
                    }
                }
                self.serverCore = core
                WASIVirtualEnvironment.shared.syncActiveServerCore(core, serverName: name)
                self.startedAt = Date()
                self.boundInterface = "wasm0"
                self.boundAddress = "\(nodeAddr.network).\(nodeAddr.node).\(sock.number)"
                self.connectedSessions = []
                self.connectedClients = 0

                try? sock.registerNBPName(object: name, type: "AFPServer", zone: "*")

                let watcher = Task { @MainActor [weak self] in
                    await core.waitUntilListening()
                    guard let self, self.serverCore != nil else { return }
                    self.isStarting = false
                    self.isRunning = true
                    if tcpEnabled {
                        let (dsiOk, slpOk) = await WASIVirtualEnvironment.shared.startVirtualTCPServices(
                            core: core,
                            serverName: name,
                            tcpPort: tcpPortValue
                        )
                        self.boundTCPAddress = dsiOk ? (tcpPortValue == 548 ? "10.0.2.1" : "10.0.2.1:\(tcpPortValue)") : ""
                        self.boundTCPPort = dsiOk ? tcpPortValue : 0
                        self.slpActive = slpOk
                        self.statusMessage = dsiOk
                            ? "Sharing \"\(name)\" on wasm0 & TCP/IP (\(self.boundTCPAddress))"
                            : "Sharing \"\(name)\" on wasm0"
                    } else {
                        self.boundTCPAddress = ""
                        self.boundTCPPort = 0
                        self.slpActive = false
                        self.statusMessage = "Sharing \"\(name)\" on wasm0"
                    }
                    WASIVirtualEnvironment.shared.markServerRunning(true)
                }

                try await core.start()
                watcher.cancel()
            } catch is CancellationError {
                // Normal stop
            } catch {
                self.errorMessage = error.localizedDescription
            }

            if let boundSock {
                WASIVirtualEnvironment.shared.clearServerSocketIfCurrent(boundSock)
            }
            await WASIVirtualEnvironment.shared.stopVirtualTCPServices()
            self.serverCore = nil
            self.liveVolumeIDs.removeAll()
            self.liveVolumeMeta.reset([:])
            self.isStarting = false
            self.isRunning = false
            self.boundTCPAddress = ""
            self.boundTCPPort = 0
            self.slpActive = false
            self.connectedSessions = []
            self.connectedClients = 0
            self.statusMessage = "AppleShare is off."
            WASIVirtualEnvironment.shared.markServerRunning(false)
        }
    }
}

#endif
