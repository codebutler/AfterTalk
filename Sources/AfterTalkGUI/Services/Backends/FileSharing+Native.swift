// FileSharing+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `FileSharingService` (matched by `WASI/Backends/FileSharing+WASI.swift`).

#if !os(WASI)

import Foundation
import AFPProtocol
import AFPServer
import AFPSession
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
            do {
                let share = try AFPVolumeFactory.makeShare(
                    from: vol,
                    volumeID: nextVolID,
                    allowGuest: allowGuest,
                    serverReadOnly: effectiveRO,
                    remotePassword: resolveProxyPassword(for: vol)
                )
                serverVolumes.append(share.volume)
                volumeAccess[nextVolID] = share.access
            } catch {
                errorMessage = PlatinumForm.friendlyError(error)
                return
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

        let ioFactory: (@Sendable () throws -> any AppleTalkDatagramIO)?
        if useAppleTalk {
            do {
                let transport = try AppleTalkDatagramOpener.resolveTransport(interface: interfaceName)
                ioFactory = try AppleTalkDatagramOpener.makeServerIOFactory(
                    transport: transport,
                    mode: RuntimeMode(useXPC: useXPC),
                    preferredNode: node == 0 ? nil : node
                )
            } catch {
                isStarting = false
                errorMessage = PlatinumForm.friendlyError(error)
                return
            }
        } else {
            ioFactory = nil
        }

        let tcpEnabled = enableTCP
        runner.start { [self] run in
            let core = try await AFPServerCore(config: config, volumes: serverVolumes, ioFactory: ioFactory)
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
            boundInterface = interfaceName
            boundAddress = useAppleTalk ? "\(net).\(node).250" : "—"

            // `start` returns when the server has ended.
            let serving = Task { try await core.start() }
            run.onStop { serving.cancel() }
            guard await core.waitUntilListening() else { return try await serving.value }
            let slp = await core.isSLPActive
            let actualPort = tcpEnabled ? (await core.boundTCPPort ?? parsedTCPPort) : 0
            try run.checkWanted()
            isStarting = false
            isRunning = true
            slpActive = slp
            boundTCPPort = actualPort
            if tcpEnabled {
                let host = DSINetworkAddressHelper.localIPv4Addresses().first ?? "127.0.0.1"
                boundTCPAddress = actualPort == 548 ? host : "\(host):\(actualPort)"
            }
            if tcpEnabled && useAppleTalk {
                statusMessage = "Sharing \"\(name)\" on \(ifaceLabel) & TCP/IP (\(boundTCPAddress))"
            } else if tcpEnabled {
                statusMessage = "Sharing \"\(name)\" on TCP/IP (\(boundTCPAddress))"
            } else {
                statusMessage = "Sharing \"\(name)\" on \(ifaceLabel)"
            }
            try await serving.value
        } ended: { [self] error in
            showEnded(error.map { StartProblem(Self.startupError($0)) })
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
