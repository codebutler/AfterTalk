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
        let serverVol: any AFPServerVolume
        do {
            serverVol = try AFPVolumeFactory.makeVolume(
                from: vol,
                volumeID: vid,
                forceReadOnly: effectiveReadOnly,
                remotePassword: vol.isRemoteAFP ? resolveProxyPassword(for: vol.id) : nil
            )
        } catch {
            errorMessage = PlatinumForm.friendlyError(error)
            return vid
        }
        let access = AFPVolumeAccess(
            guestAllowed: guestAllowed,
            guestReadOnly: effectiveReadOnly || vol.isDiskImage || vol.guestReadOnly,
            p2pAudience: vol.p2pAudience
        )
        await core.addVolume(serverVol, access: access)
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
        var serverVolumes: [any AFPServerVolume] = []
        var volumeAccess: [UInt16: AFPVolumeAccess] = [:]
        var volMetaByID: [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)] = [:]
        var assignedIDs: [UUID: UInt16] = [:]
        var nextVolID: UInt16 = 1
        for vol in volumes {
            let effectiveRO = effectiveReadOnly(for: vol)
            let createdVol: any AFPServerVolume
            do {
                createdVol = try AFPVolumeFactory.makeVolume(
                    from: vol,
                    volumeID: nextVolID,
                    forceReadOnly: effectiveRO,
                    remotePassword: vol.isRemoteAFP ? resolveProxyPassword(for: vol.id) : nil
                )
            } catch {
                errorMessage = PlatinumForm.friendlyError(error)
                return
            }
            serverVolumes.append(createdVol)
            volumeAccess[nextVolID] = access(for: vol)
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
            interface: interfaceName,
            localNode: node,
            network: net,
            enableAppleTalk: useAppleTalk,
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
            minimumPasswordLength: minimumPasswordLength,
            disallowSamePassword: disallowSamePassword,
            loginMessage: loginMessage,
            volumeAccess: volumeAccess,
            volumeStateDirectory: AFPVolumeStateStore.defaultDirectory
        )
        if let mgr = p2pManagerProvider?() {
            let metaRegistry = liveVolumeMeta
            config.dynamicAccessResolver = mgr.makeAFPAccessResolver { vid in metaRegistry.lookup(volumeID: vid) }
            config.sessionOriginResolver = mgr.makeAFPSessionOriginResolver()
        }

        isStarting = true
        let ifaceLabel = useAppleTalk ? NetworkInterfaceDisplay.shortLabel(for: interfaceName) : "TCP/IP"
        statusMessage = "Starting \"\(name)\" on \(ifaceLabel)..."

        #if os(macOS)
        let ioFactory: (@Sendable () throws -> any AppleTalkDatagramIO)? = (useAppleTalk && useXPC)
            ? { @Sendable () throws -> any AppleTalkDatagramIO in XPCDDPDatagramIO() }
            : nil
        #else
        let ioFactory: (@Sendable () throws -> any AppleTalkDatagramIO)? = nil
        #endif

        runToken &+= 1
        let myToken = runToken
        let tcpEnabled = enableTCP
        let earlierStop = pendingStop
        serverTask = Task { @MainActor [weak self] in
            await earlierStop?.value
            guard let self, self.runToken == myToken, !Task.isCancelled else { return }
            var createdCore: AFPServerCore?
            do {
                let core = try await AFPServerCore(config: config, volumes: serverVolumes, ioFactory: ioFactory)
                createdCore = core
                guard self.runToken == myToken, !Task.isCancelled else {
                    await core.stop()
                    return
                }
                await core.setSessionObserver { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.runToken == myToken, self.serverCore === core else { return }
                        let sessions = await core.sessions()
                        guard self.runToken == myToken, self.serverCore === core else { return }
                        self.connectedSessions = sessions
                        self.connectedClients = sessions.count
                    }
                }
                guard self.runToken == myToken, !Task.isCancelled else {
                    await core.stop()
                    return
                }
                self.serverCore = core
                self.onServerStateChanged?(core)
                self.startedAt = Date()
                self.boundInterface = interfaceName
                self.boundAddress = useAppleTalk ? "\(net).\(node).250" : "—"
                self.connectedSessions = []
                self.connectedClients = 0

                let statusWatcher = Task { @MainActor [weak self] in
                    guard await core.waitUntilListening(), let self, !Task.isCancelled, self.runToken == myToken, self.serverCore === core else { return }
                    let slp = await core.isSLPActive
                    let actualPort = tcpEnabled ? (await core.boundTCPPort ?? parsedTCPPort) : 0
                    guard !Task.isCancelled, self.runToken == myToken, self.serverCore === core else { return }
                    self.isStarting = false
                    self.isRunning = true
                    self.slpActive = slp
                    if tcpEnabled {
                        self.boundTCPPort = actualPort
                        let hostIP = DSINetworkAddressHelper.localIPv4Addresses().first ?? "127.0.0.1"
                        self.boundTCPAddress = actualPort == 548 ? hostIP : "\(hostIP):\(actualPort)"
                    } else {
                        self.boundTCPPort = 0
                        self.boundTCPAddress = ""
                    }
                    if tcpEnabled && useAppleTalk {
                        self.statusMessage = "Sharing \"\(name)\" on \(ifaceLabel) & TCP/IP (\(self.boundTCPAddress))"
                    } else if tcpEnabled {
                        self.statusMessage = "Sharing \"\(name)\" on TCP/IP (\(self.boundTCPAddress))"
                    } else {
                        self.statusMessage = "Sharing \"\(name)\" on \(ifaceLabel)"
                    }
                }

                try await core.start()
                statusWatcher.cancel()
            } catch is CancellationError {
                if let core = createdCore {
                    await core.stop()
                }
            } catch {
                if let core = createdCore {
                    await core.stop()
                }
                if self.runToken == myToken {
                    self.errorMessage = Self.startupError(error)
                }
            }

            guard self.runToken == myToken else { return }
            self.resetRunState()
            if self.errorMessage.isEmpty {
                self.statusMessage = "AppleShare is off."
            } else {
                self.statusMessage = "AppleShare stopped."
            }
        }
    }

    private static func startupError(_ error: any Error) -> String {
        #if os(macOS)
        if let bpf = error as? BPFDevice.BPFError {
            switch bpf {
            case .openFailed(EACCES), .openFailed(EPERM), .ioctlFailed(_, EACCES), .ioctlFailed(_, EPERM):
                return "EtherTalk needs BPF access. Install the helper or choose TCP/IP Only under Share on."
            case .noAvailableDevice:
                return "No BPF device available. Close other packet capture apps or choose TCP/IP Only."
            default:
                return "EtherTalk BPF failed (\(bpf)). Check the interface or choose TCP/IP Only."
            }
        }
        #endif
        return PlatinumForm.friendlyError(error)
    }
}

#endif
