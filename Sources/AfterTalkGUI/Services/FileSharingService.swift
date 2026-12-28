// FileSharingService.swift
// AfterTalkGUI
//
// In-app AFP 2.x EtherTalk File Sharing server (equivalent to `aft afp serve`).
// Persists server configuration and shared folders across launches, tracks interface
// by stable BSD name, routes through AfterTalk Helper when needed, and records live
// bound runtime interface/address for the Activity panel.

import Foundation
import AFPProtocol
import AFPServer
import AppleTalkCore
import AppleTalkP2P
import SwiftImGui

typealias SharedVolumeConfig = AFPSharedVolumeConfig

/// Thread-safe live metadata table backing `P2PManager.makeAFPAccessResolver` so live
/// shared-folder adds, removes, renames, read-only toggles, and P2P audience edits take
/// effect immediately for connected P2P peers without restarting `AFPServerCore`.
final class LiveVolumeMetaRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)] = [:]

    func reset(_ map: [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)]) {
        lock.lock()
        entries = map
        lock.unlock()
    }

    func set(volumeID: UInt16, name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool) {
        lock.lock()
        entries[volumeID] = (name, defaultAudience, isReadOnly)
        lock.unlock()
    }

    func remove(volumeID: UInt16) {
        lock.lock()
        entries.removeValue(forKey: volumeID)
        lock.unlock()
    }

    func lookup(volumeID: UInt16) -> (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        return entries[volumeID]
    }
}

private struct PersistedFileSharingConfig: Codable {
    var serverName: String
    var selectedInterface: String
    var networkNumber: String
    var localNode: String
    var allowGuest: Bool
    var readOnly: Bool
    var authUsername: String
    var volumes: [SharedVolumeConfig]
    var enableTCP: Bool?
    var tcpPort: String?
    var enableBonjour: Bool?
    var enableSLP: Bool?
    var autoStart: Bool?
    var allowChangePassword: Bool?
    var loginMessage: String?
}

@MainActor
final class FileSharingService {
    private static let defaultsKey = "AfterTalkGUI.FileSharingConfig.v1"

    @State var serverName: String = Host.current().localizedName ?? AFPServerConfig.Defaults.serverName
    @State var selectedInterface: String = ""
    @State var networkNumber: String = "\(AFPServerConfig.Defaults.network)"
    @State var localNode: String = "1"
    @State var enableTCP: Bool = AFPServerConfig.Defaults.enableTCP
    @State var tcpPort: String = "\(AFPServerConfig.Defaults.tcpPort)"
    @State var enableBonjour: Bool = AFPServerConfig.Defaults.enableBonjour
    @State var enableSLP: Bool = AFPServerConfig.Defaults.enableSLP
    @State var autoStart: Bool = false
    @State var allowGuest: Bool = AFPServerConfig.Defaults.allowGuest
    @State var readOnly: Bool = false
    @State var authUsername: String = ""
    @State var authPassword: String = ""
    @State var allowChangePassword: Bool = AFPServerConfig.Defaults.allowChangePassword
    @State var loginMessage: String = AFPServerConfig.Defaults.loginMessage
    @State var broadcastMessage: String = ""

    /// Non-UI advanced options used by MCP parity (`service_start` / `AFPServerConfig.build`).
    var tcpHost: String = AFPServerConfig.Defaults.tcpHost
    var slpPort: UInt16 = AFPServerConfig.Defaults.slpPort
    var machineType: String = AFPServerConfig.Defaults.machineType
    var minimumPasswordLength: Int = AFPServerConfig.Defaults.minimumPasswordLength
    var disallowSamePassword: Bool = AFPServerConfig.Defaults.disallowSamePassword
    var additionalUsers: [(username: String, password: String)] = []

    @State var volumes: [SharedVolumeConfig] = []
    @State var selectedVolumeIndex: Int32 = -1

    @State var selectedTabIndex: Int32 = 0
    @State var showServerInfo: Bool = true
    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var statusMessage: String = "AppleShare is off."
    @State var broadcastFeedback: String = ""
    @State var errorMessage: String = ""
    @State var connectedClients: Int = 0
    @State var connectedSessions: [AFPServerSessionInfo] = []
    @State var selectedSessionIndex: Int32 = -1

    /// Live bound runtime values captured when the server starts (shown in Server Info).
    var boundInterface: String = ""
    var boundAddress: String = ""
    var boundTCPAddress: String = ""
    var boundTCPPort: UInt16 = 0
    var slpActive: Bool = false
    var startedAt: Date?

    var serverCore: AFPServerCore?
    var serverTask: Task<Void, Never>?
    /// Maps each `SharedVolumeConfig.id` to its live AFP `VolumeID` while `serverCore` is running.
    var liveVolumeIDs: [UUID: UInt16] = [:]
    /// Thread-safe live metadata table queried by `P2PManager.makeAFPAccessResolver`.
    let liveVolumeMeta = LiveVolumeMetaRegistry()
    var onServerStateChanged: ((AFPServerCore?) -> Void)?
    var p2pManagerProvider: (() -> P2PManager?)?

    init() {
        loadPersistedConfig()
    }

    func persistConfig() {
        let cfg = PersistedFileSharingConfig(
            serverName: serverName,
            selectedInterface: selectedInterface,
            networkNumber: networkNumber,
            localNode: localNode,
            allowGuest: allowGuest,
            readOnly: readOnly,
            authUsername: authUsername,
            volumes: volumes,
            enableTCP: enableTCP,
            tcpPort: tcpPort,
            enableBonjour: enableBonjour,
            enableSLP: enableSLP,
            autoStart: autoStart,
            allowChangePassword: allowChangePassword,
            loginMessage: loginMessage
        )
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private func loadPersistedConfig() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let cfg = try? JSONDecoder().decode(PersistedFileSharingConfig.self, from: data) else {
            return
        }
        serverName = cfg.serverName
        selectedInterface = cfg.selectedInterface
        networkNumber = cfg.networkNumber
        localNode = cfg.localNode
        allowGuest = cfg.allowGuest
        readOnly = cfg.readOnly
        authUsername = cfg.authUsername
        volumes = cfg.volumes
        enableTCP = cfg.enableTCP ?? AFPServerConfig.Defaults.enableTCP
        tcpPort = cfg.tcpPort ?? "\(AFPServerConfig.Defaults.tcpPort)"
        enableBonjour = cfg.enableBonjour ?? AFPServerConfig.Defaults.enableBonjour
        enableSLP = cfg.enableSLP ?? AFPServerConfig.Defaults.enableSLP
        autoStart = cfg.autoStart ?? false
        allowChangePassword = cfg.allowChangePassword ?? AFPServerConfig.Defaults.allowChangePassword
        loginMessage = cfg.loginMessage ?? AFPServerConfig.Defaults.loginMessage
        selectedVolumeIndex = volumes.isEmpty ? -1 : 0
    }

    /// Effective read-only status for `volume`, combining global `readOnly` and per-folder `isReadOnly`.
    func effectiveReadOnly(for volume: SharedVolumeConfig) -> Bool {
        readOnly || volume.isReadOnly
    }

    /// Add a shared folder from the UI. When AppleShare is already running, registers the
    /// volume live on `AFPServerCore` without restarting the server.
    func addVolume(url: URL) {
        let name = url.lastPathComponent.isEmpty ? "Shared" : url.lastPathComponent
        let resolvedPath = url.isFileURL ? url.path : url.absoluteString
        addVolume(name: name, path: resolvedPath)
    }

    /// Add a shared folder by display name and backend path (native filesystem path or
    /// browser File System Access `fsa://` handle). Registers it live on `AFPServerCore`
    /// when AppleShare is running.
    func addVolume(name rawName: String, path: String, isReadOnly: Bool = false) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "Shared" : trimmed
        guard !volumes.contains(where: { $0.path == path }) else { return }
        if isRunning {
            guard validateSharedFolderPath(path) else {
                errorMessage = "Folder does not exist: \(path)"
                return
            }
            errorMessage = ""
        }
        let vol = SharedVolumeConfig(name: name, path: path, isReadOnly: isReadOnly)
        volumes.append(vol)
        selectedVolumeIndex = Int32(volumes.count - 1)
        persistConfig()
        if isRunning, let core = serverCore {
            let effectiveRO = effectiveReadOnly(for: vol)
            let guestAllowed = allowGuest
            Task { @MainActor [weak self] in
                guard let self, self.serverCore != nil else { return }
                await self.registerLiveVolume(vol, on: core, effectiveReadOnly: effectiveRO, guestAllowed: guestAllowed)
            }
        }
    }

    /// Add a shared folder asynchronously (used by MCP live `add_volume` action), registering
    /// it immediately on the running `AFPServerCore` when active.
    @discardableResult
    func addVolumeLive(
        name: String,
        path: String,
        isReadOnly: Bool = false,
        p2pAudience: AFPP2PAudience = .localLANOnly,
        isTimeMachineTarget: Bool = false,
        quotaMegabytes: UInt64? = nil
    ) async -> (volume: SharedVolumeConfig, volumeID: UInt16?)? {
        guard validateSharedFolderPath(path) else {
            errorMessage = "Folder does not exist: \(path)"
            return nil
        }
        guard !volumes.contains(where: { $0.path == path }) else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmed.isEmpty ? (URL(fileURLWithPath: path).lastPathComponent) : trimmed
        let vol = SharedVolumeConfig(
            name: resolvedName.isEmpty ? "Shared" : resolvedName,
            path: path,
            p2pAudience: p2pAudience,
            isReadOnly: isReadOnly,
            isTimeMachineTarget: isTimeMachineTarget && !isReadOnly,
            quotaMegabytes: quotaMegabytes
        )
        errorMessage = ""
        volumes.append(vol)
        selectedVolumeIndex = Int32(volumes.count - 1)
        persistConfig()
        if isRunning, let core = serverCore {
            let vid = await registerLiveVolume(
                vol,
                on: core,
                effectiveReadOnly: effectiveReadOnly(for: vol),
                guestAllowed: allowGuest
            )
            return (vol, vid)
        }
        return (vol, nil)
    }

    @discardableResult
    private func registerLiveVolume(
        _ vol: SharedVolumeConfig,
        on core: AFPServerCore,
        effectiveReadOnly: Bool,
        guestAllowed: Bool
    ) async -> UInt16 {
        let vid = await core.allocateVolumeID()
        liveVolumeIDs[vol.id] = vid
        liveVolumeMeta.set(
            volumeID: vid,
            name: vol.name,
            defaultAudience: vol.p2pAudience,
            isReadOnly: effectiveReadOnly
        )
        return await attachLocalFilesystemVolume(
            core: core,
            vol: vol,
            vid: vid,
            effectiveReadOnly: effectiveReadOnly,
            guestAllowed: guestAllowed
        )
    }

    /// Remove the currently selected shared folder. Refuses to remove the last folder while
    /// AppleShare is running; otherwise unshares it live on `AFPServerCore` without restarting.
    func removeSelectedVolume() {
        let idx = Int(selectedVolumeIndex)
        guard idx >= 0, idx < volumes.count else { return }
        if (isRunning || isStarting) && volumes.count <= 1 {
            return
        }
        let removed = volumes.remove(at: idx)
        if selectedVolumeIndex >= Int32(volumes.count) {
            selectedVolumeIndex = Int32(volumes.count) - 1
        }
        persistConfig()
        if let vid = liveVolumeIDs.removeValue(forKey: removed.id) {
            liveVolumeMeta.remove(volumeID: vid)
            if let core = serverCore {
                Task { @MainActor in
                    await core.removeVolume(volumeID: vid)
                }
            }
        }
    }

    /// Remove a shared folder by live `volumeID` or `name` (used by MCP `remove_volume`).
    @discardableResult
    func removeVolumeLive(volumeID: UInt16? = nil, name: String? = nil) async -> Bool {
        if (isRunning || isStarting) && volumes.count <= 1 {
            return false
        }
        let matchIndex: Int? = {
            if let vid = volumeID, let uuid = liveVolumeIDs.first(where: { $0.value == vid })?.key {
                return volumes.firstIndex(where: { $0.id == uuid })
            }
            if let name {
                return volumes.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
            }
            return nil
        }()
        guard let idx = matchIndex else { return false }
        let removed = volumes.remove(at: idx)
        if selectedVolumeIndex >= Int32(volumes.count) {
            selectedVolumeIndex = Int32(volumes.count) - 1
        }
        persistConfig()
        if let vid = liveVolumeIDs.removeValue(forKey: removed.id) {
            liveVolumeMeta.remove(volumeID: vid)
            if let core = serverCore {
                await core.removeVolume(volumeID: vid)
            }
        }
        return true
    }

    /// Update a shared folder's name, per-folder read-only flag, P2P audience, Time Machine
    /// target toggle, and/or volume quota. Persists config and forwards the live update directly
    /// to the running `AFPServerCore`.
    func updateVolume(
        at index: Int,
        name: String? = nil,
        isReadOnly: Bool? = nil,
        p2pAudience: AFPP2PAudience? = nil,
        isTimeMachineTarget: Bool? = nil,
        quotaMegabytes: UInt64?? = nil
    ) {
        guard index >= 0, index < volumes.count else { return }
        if let name { volumes[index].name = name }
        if let isReadOnly { volumes[index].isReadOnly = isReadOnly }
        if let p2pAudience { volumes[index].p2pAudience = p2pAudience }
        if let isTimeMachineTarget { volumes[index].isTimeMachineTarget = isTimeMachineTarget }
        if let quotaMegabytes {
            volumes[index].quotaMegabytes = (quotaMegabytes ?? 0) > 0 ? quotaMegabytes : nil
        }
        let updated = volumes[index]
        persistConfig()

        guard isRunning, let core = serverCore, let vid = liveVolumeIDs[updated.id] else { return }
        let trimmedName = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = trimmedName.isEmpty ? nil : trimmedName
        let effectiveRO = effectiveReadOnly(for: updated)
        if let metaName = effectiveName ?? liveVolumeMeta.lookup(volumeID: vid)?.name {
            liveVolumeMeta.set(
                volumeID: vid,
                name: metaName,
                defaultAudience: updated.p2pAudience,
                isReadOnly: effectiveRO
            )
        }
        let access = AFPVolumeAccess(
            guestAllowed: allowGuest,
            guestReadOnly: effectiveRO,
            p2pAudience: updated.p2pAudience
        )
        let effectiveTM = updated.isTimeMachineTarget && !effectiveRO
        let quotaUpdate: UInt64?? = quotaMegabytes != nil ? .some(updated.quotaMegabytes) : nil
        Task { @MainActor in
            await core.updateVolume(
                volumeID: vid,
                name: effectiveName,
                isReadOnly: effectiveRO,
                access: access,
                isTimeMachineTarget: effectiveTM,
                quotaMegabytes: quotaUpdate
            )
        }
    }

    /// Update a shared folder asynchronously by live `volumeID` or `name` (used by MCP `update_volume`).
    @discardableResult
    func updateVolumeLive(
        volumeID: UInt16? = nil,
        name: String? = nil,
        newName: String? = nil,
        isReadOnly: Bool? = nil,
        p2pAudience: AFPP2PAudience? = nil,
        isTimeMachineTarget: Bool? = nil,
        quotaMegabytes: UInt64?? = nil
    ) async -> Bool {
        let matchIndex: Int? = {
            if let vid = volumeID, let uuid = liveVolumeIDs.first(where: { $0.value == vid })?.key {
                return volumes.firstIndex(where: { $0.id == uuid })
            }
            if let name {
                return volumes.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
            }
            return nil
        }()
        guard let idx = matchIndex else { return false }
        if let newName {
            let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { volumes[idx].name = trimmed }
        }
        if let isReadOnly { volumes[idx].isReadOnly = isReadOnly }
        if let p2pAudience { volumes[idx].p2pAudience = p2pAudience }
        if let isTimeMachineTarget { volumes[idx].isTimeMachineTarget = isTimeMachineTarget }
        if let quotaMegabytes {
            volumes[idx].quotaMegabytes = (quotaMegabytes ?? 0) > 0 ? quotaMegabytes : nil
        }
        let updated = volumes[idx]
        persistConfig()

        guard isRunning, let core = serverCore, let vid = liveVolumeIDs[updated.id] else {
            return true
        }
        let effectiveRO = effectiveReadOnly(for: updated)
        liveVolumeMeta.set(
            volumeID: vid,
            name: updated.name,
            defaultAudience: updated.p2pAudience,
            isReadOnly: effectiveRO
        )
        let access = AFPVolumeAccess(
            guestAllowed: allowGuest,
            guestReadOnly: effectiveRO,
            p2pAudience: updated.p2pAudience
        )
        let effectiveTM = updated.isTimeMachineTarget && !effectiveRO
        let quotaUpdate: UInt64?? = quotaMegabytes != nil ? .some(updated.quotaMegabytes) : nil
        return await core.updateVolume(
            volumeID: vid,
            name: updated.name,
            isReadOnly: effectiveRO,
            access: access,
            isTimeMachineTarget: effectiveTM,
            quotaMegabytes: quotaUpdate
        )
    }

    /// Return live volume snapshots from `AFPServerCore` when running, or configured volumes when stopped.
    func activeVolumeSnapshots() async -> [AFPServerVolumeSnapshot] {
        if let core = serverCore {
            return await core.activeVolumes()
        }
        return volumes.enumerated().map { idx, vol in
            let effectiveRO = effectiveReadOnly(for: vol)
            return AFPServerVolumeSnapshot(
                volumeID: UInt16(idx + 1),
                name: vol.name,
                isReadOnly: effectiveRO,
                access: AFPVolumeAccess(
                    guestAllowed: allowGuest,
                    guestReadOnly: effectiveRO,
                    p2pAudience: vol.p2pAudience
                ),
                isTimeMachineTarget: vol.isTimeMachineTarget && !effectiveRO,
                quotaMegabytes: vol.quotaMegabytes
            )
        }
    }

    func start(
        availableInterfaces: [String],
        useXPC: Bool = false,
        enableAppleTalk: Bool = true,
        allowEphemeralPort: Bool = false
    ) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        broadcastFeedback = ""

        guard !volumes.isEmpty else {
            errorMessage = "Add at least one folder to share before starting AppleShare."
            return
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        let useAppleTalk: Bool
        if enableAppleTalk && !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
            useAppleTalk = true
        } else if enableAppleTalk, let first = validInterfaces.first {
            interfaceName = first
            selectedInterface = first
            useAppleTalk = true
        } else if enableTCP {
            interfaceName = ""
            useAppleTalk = false
        } else {
            errorMessage = "No active network interface is available."
            return
        }

        let parsedTCPPort = UInt16(tcpPort.trimmingCharacters(in: .whitespaces)) ?? AFPServerConfig.Defaults.tcpPort
        if enableTCP && parsedTCPPort == 0 && !allowEphemeralPort {
            errorMessage = "Enter a valid TCP port (1–65535)."
            return
        }

        let trimmedUser = authUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let users = AFPServerConfig.makeUsers(
            username: trimmedUser.isEmpty ? nil : trimmedUser,
            password: authPassword,
            additional: additionalUsers,
            canChangePassword: allowChangePassword
        )
        if !allowGuest && users.isEmpty {
            errorMessage = "Disabling guest access requires a username."
            return
        }

        let net = UInt16(networkNumber.trimmingCharacters(in: .whitespaces)) ?? AFPServerConfig.Defaults.network
        let rawNode = Int(localNode.trimmingCharacters(in: .whitespaces)) ?? 1
        let node = UInt8(max(1, min(254, rawNode)))
        let name = serverName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AFPServerConfig.Defaults.serverName
            : serverName.trimmingCharacters(in: .whitespacesAndNewlines)

        startNativeFileSharing(
            interfaceName: interfaceName,
            useAppleTalk: useAppleTalk,
            useXPC: useXPC,
            parsedTCPPort: parsedTCPPort,
            users: users,
            net: net,
            node: node,
            name: name,
            allowEphemeralPort: allowEphemeralPort
        )
    }

    func sendMessageToClients() {
        let msg = broadcastMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRunning, let core = serverCore, !msg.isEmpty else { return }
        Task { @MainActor [weak self] in
            let delivered = await core.sendServerMessage(msg)
            self?.broadcastFeedback = "Sent message to \(PlatinumForm.plural(delivered, "user"))."
            self?.broadcastMessage = ""
        }
    }

    func broadcastMessage(_ message: String) async -> Int {
        guard isRunning, let core = serverCore else { return 0 }
        let delivered = await core.sendServerMessage(message)
        broadcastFeedback = "Sent message to \(PlatinumForm.plural(delivered, "user"))."
        return delivered
    }

    func disconnectPeer(peerID: String) async {
        guard isRunning, let core = serverCore else { return }
        await core.disconnectPeer(peerID: peerID)
    }

    func disconnectSession(id: UInt32, graceSeconds: Int? = nil, message: String? = nil) async -> Bool {
        guard isRunning, let core = serverCore else { return false }
        let grace: Duration = graceSeconds.map { .seconds(max(0, $0)) } ?? .zero
        return await core.disconnectSession(id: id, grace: grace, message: message)
    }

    func cancelShutdown(message: String? = nil) async -> Int {
        guard let core = serverCore else { return 0 }
        return await core.cancelShutdown(message: message)
    }

    func setLoginMessage(_ message: String) async {
        loginMessage = message
        persistConfig()
        if let core = serverCore {
            await core.setLoginMessage(message)
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard let core = serverCore else {
            serverTask?.cancel()
            serverTask = nil
            isStarting = false
            isRunning = false
            boundInterface = ""
            boundAddress = ""
            boundTCPAddress = ""
            boundTCPPort = 0
            statusMessage = "AppleShare is off."
            return
        }
        statusMessage = "Stopping AppleShare..."
        Task {
            await core.stop()
        }
    }

    func stopAndWait(graceSeconds: Int? = nil, message: String? = nil) async {
        guard let core = serverCore else {
            stop()
            return
        }
        statusMessage = "Stopping AppleShare..."
        if let grace = graceSeconds, grace > 0 {
            await core.stop(grace: .seconds(grace), message: message)
        } else {
            await core.stop()
        }
        await serverTask?.value
    }
}
