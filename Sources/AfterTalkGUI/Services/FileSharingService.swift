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

@MainActor
final class FileSharingService {
    static let settings = StoredSettings<FileSharingService>(
        key: "AfterTalkGUI.FileSharingConfig.v1",
        fields: [
            .value("serverName", \.serverName),
            .value("selectedInterface", \.selectedInterface),
            .value("networkNumber", \.networkNumber),
            .value("localNode", \.localNode),
            .value("allowGuest", \.allowGuest),
            .value("readOnly", \.readOnly),
            .value("authUsername", \.authUsername),
            .value("volumes", get: { service in
                service.volumes.map { volume in
                    var copy = volume
                    copy.remoteAFPConfig = copy.remoteAFPConfig?.withoutSecrets()
                    return copy
                }
            }, set: { $0.volumes = $1 }),
            .value("enableTCP", \.enableTCP),
            .value("tcpPort", \.tcpPort),
            .value("enableBonjour", \.enableBonjour),
            .value("enableSLP", \.enableSLP),
            .value("autoStart", \.autoStart),
            .value("allowChangePassword", \.allowChangePassword),
            .value("loginMessage", \.loginMessage),
        ]
    )

    var runToken: UInt64 = 0
    /// The previous server closing its ports; the next start waits for it.
    var pendingStop: Task<Void, Never>?

    @State var serverName: String = Host.current().localizedName ?? AFPServerConfig.Defaults.serverName
    /// A persisted picker choice distinct from the empty (automatic) interface.
    static let tcpOnlyInterface = "TCP/IP Only"
    @State var selectedInterface: String = ""
    var isTCPOnly: Bool { selectedInterface == Self.tcpOnlyInterface }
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

    /// In-memory password cache for bridged Remote AFP-over-TCP volumes (macOS also persists in Keychain).
    var proxyVolumePasswords: [UUID: String] = [:]

    // Modal state for adding/editing a Bridged Remote AFP (TCP) Volume in Settings -> AppleShare
    @State var showProxyVolumeModal: Bool = false
    var editingProxyVolumeID: UUID? = nil
    /// Key of the currently chosen compatible TCP `SavedServer` in the Add/Edit Remote AFP Volume
    /// modal, or `nil` when "Add New Server..." manual entry mode is active.
    @State var proxySelectedSavedServerKey: String? = nil
    @State var proxyHost: String = ""
    @State var proxyPort: String = "\(RemoteAFPProxyConfig.defaultPort)"
    @State var proxyRemoteVolume: String = ""
    @State var proxyDisplayName: String = ""
    @State var proxyIsGuest: Bool = true
    @State var proxyUsername: String = ""
    @State var proxyPassword: String = ""
    @State var proxyHasSavedPassword: Bool = false
    @State var proxyIsReadOnly: Bool = false
    @State var proxyGuestsCanWrite: Bool = false
    @State var proxyP2PAudienceIndex: Int32 = 0
    @State var proxyModalError: String = ""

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

    /// Password as last read from or written to the credential store, so an unreadable entry is
    /// not erased by the next unrelated settings change.
    private var storedPassword = ""
    var serverCore: AFPServerCore?
    var serverTask: Task<Void, Never>?
    /// Maps each `SharedVolumeConfig.id` to its live AFP `VolumeID` while `serverCore` is running.
    var liveVolumeIDs: [UUID: UInt16] = [:]
    /// Thread-safe live metadata table queried by `P2PManager.makeAFPAccessResolver`.
    let liveVolumeMeta = LiveVolumeMetaRegistry()
    var onServerStateChanged: ((AFPServerCore?) -> Void)?
    var p2pManagerProvider: (() -> P2PManager?)?
    /// Called when the levels set for single peers have moved to a share's new name.
    var onPeerOverridesMoved: (() -> Void)?

    private let persistsSettings: Bool

    init(persistsSettings: Bool = true) {
        self.persistsSettings = persistsSettings
        if persistsSettings { loadPersistedConfig() }
    }

    /// Keep the account password in the Keychain (or the encrypted vault on Linux), never in preferences.
    private func persistPassword() {
        guard authPassword != storedPassword else { return }
        if GUIKeychain.saveServiceSecret(authPassword, for: .appleShare) {
            storedPassword = authPassword
        }
    }

    func persistConfig() {
        guard persistsSettings else { return }
        persistPassword()
        Self.settings.save(self)
    }

    private func loadPersistedConfig() {
        guard Self.settings.load(into: self) else { return }
        authPassword = GUIKeychain.loadServiceSecret(.appleShare) ?? ""
        storedPassword = authPassword
        selectedVolumeIndex = volumes.isEmpty ? -1 : 0
    }

    /// Effective read-only status for `volume`, combining global `readOnly`, per-folder
    /// `isReadOnly`, and immutable read-only status for classic disk image volumes.
    func effectiveReadOnly(for volume: SharedVolumeConfig) -> Bool {
        readOnly || volume.isReadOnly || volume.isDiskImage
    }

    /// Who may open `volume`, and whether guests may change files on it.
    func access(for volume: SharedVolumeConfig) -> AFPVolumeAccess {
        volume.access(allowGuest: allowGuest, serverReadOnly: readOnly)
    }

    func resolveProxyPassword(for volume: SharedVolumeConfig) -> String? {
        volume.isRemoteAFP ? resolveProxyPassword(for: volume.id) : nil
    }

    /// Resolve the stored password for a bridged Remote AFP volume from the in-memory cache
    /// or macOS Keychain (never stored in UserDefaults JSON).
    func resolveProxyPassword(for volumeID: UUID) -> String? {
        if let cached = proxyVolumePasswords[volumeID], !cached.isEmpty {
            return cached
        }
        return GUIKeychain.loadProxyVolumePassword(account: volumeID.uuidString)
    }

    /// Apply a compatible TCP `SavedServer` selection to the Remote AFP Volume modal,
    /// populating host, port, auth mode, Keychain password, and (when blank) the server's last volume.
    func applySavedServerToProxyModal(_ server: SavedServer) {
        proxySelectedSavedServerKey = server.key
        proxyHost = server.host
        proxyPort = "\(server.port)"
        proxyIsGuest = server.isGuest
        proxyUsername = server.isGuest ? "" : server.username
        if server.isGuest {
            proxyPassword = ""
            proxyHasSavedPassword = false
        } else {
            let stored = PasswordSlots.login.password(for: server)
            proxyPassword = stored ?? ""
            proxyHasSavedPassword = (stored?.isEmpty == false) || server.hasSavedPassword
        }
        if editingProxyVolumeID == nil {
            proxyRemoteVolume = server.lastVolume
            proxyDisplayName = ""
            proxyIsReadOnly = server.preferredReadOnly
        }
        proxyModalError = ""
    }

    /// Switch the Remote AFP Volume modal to manual "Add New Server..." entry mode.
    func selectAddNewServerInProxyModal() {
        proxySelectedSavedServerKey = nil
        proxyHost = ""
        proxyPort = "\(RemoteAFPProxyConfig.defaultPort)"
        proxyIsGuest = true
        proxyUsername = ""
        proxyPassword = ""
        proxyHasSavedPassword = false
        proxyModalError = ""
    }

    /// Open the Classic Platinum modal sheet to add a new bridged Remote AFP (TCP) volume.
    /// Defaults to the first compatible TCP saved server when available, or directly to
    /// manual "Add New Server..." mode when none exist.
    func openAddProxyVolumeModal(compatibleServers: [SavedServer] = []) {
        editingProxyVolumeID = nil
        proxySelectedSavedServerKey = nil
        proxyHost = ""
        proxyPort = "\(RemoteAFPProxyConfig.defaultPort)"
        proxyRemoteVolume = ""
        proxyDisplayName = ""
        proxyIsGuest = true
        proxyUsername = ""
        proxyPassword = ""
        proxyHasSavedPassword = false
        proxyIsReadOnly = false
        proxyGuestsCanWrite = false
        proxyP2PAudienceIndex = 0
        proxyModalError = ""
        if let first = compatibleServers.first {
            applySavedServerToProxyModal(first)
        }
        showProxyVolumeModal = true
    }

    /// Open the Classic Platinum modal sheet to edit an existing bridged Remote AFP (TCP) volume.
    /// Pre-selects a matching compatible TCP saved server if one exists, otherwise opens in
    /// "Add New Server..." manual mode with the volume's persisted settings populated.
    func openEditProxyVolumeModal(at index: Int, compatibleServers: [SavedServer] = []) {
        guard index >= 0, index < volumes.count else { return }
        let vol = volumes[index]
        guard vol.isRemoteAFP, let cfg = vol.remoteAFPConfig else { return }
        editingProxyVolumeID = vol.id
        proxyHost = cfg.host
        proxyPort = "\(cfg.port)"
        proxyRemoteVolume = cfg.remoteVolume
        proxyDisplayName = vol.name
        proxyIsGuest = cfg.isGuest
        proxyUsername = cfg.username
        proxyPassword = ""
        proxyHasSavedPassword = !cfg.isGuest && (resolveProxyPassword(for: vol.id) != nil)
        proxyIsReadOnly = vol.isReadOnly
        proxyGuestsCanWrite = !vol.guestReadOnly
        proxyP2PAudienceIndex = Int32(AFPP2PAudience.allCases.firstIndex(of: vol.p2pAudience) ?? 0)
        proxyModalError = ""
        if let matching = compatibleServers.first(where: { srv in
            srv.host.caseInsensitiveCompare(cfg.host) == .orderedSame
                && srv.port == cfg.port
                && srv.isGuest == cfg.isGuest
                && (cfg.isGuest || srv.username == cfg.username)
        }) {
            proxySelectedSavedServerKey = matching.key
            if !cfg.isGuest && !proxyHasSavedPassword {
                let stored = PasswordSlots.login.password(for: matching)
                proxyHasSavedPassword = (stored?.isEmpty == false) || matching.hasSavedPassword
            }
        } else {
            proxySelectedSavedServerKey = nil
        }
        showProxyVolumeModal = true
    }

    /// Add a bridged Remote AFP-over-TCP volume, storing its optional password securely in Keychain
    /// and registering it live on `AFPServerCore` if AppleShare is currently running.
    @discardableResult
    func addProxyVolume(
        config rawConfig: RemoteAFPProxyConfig,
        password: String? = nil,
        p2pAudience: AFPP2PAudience = .localLANOnly,
        guestReadOnly: Bool = true
    ) -> SharedVolumeConfig {
        let vol = saveNewProxyVolume(config: rawConfig, password: password, p2pAudience: p2pAudience, guestReadOnly: guestReadOnly)
        if isRunning, let core = serverCore {
            let effectiveRO = effectiveReadOnly(for: vol)
            let guestAllowed = allowGuest
            Task { @MainActor [weak self] in
                guard let self, self.serverCore != nil else { return }
                await self.registerLiveVolume(vol, on: core, effectiveReadOnly: effectiveRO, guestAllowed: guestAllowed)
            }
        }
        return vol
    }

    /// Add a bridged Remote AFP-over-TCP volume asynchronously (used by MCP live `add_volume`).
    @discardableResult
    func addProxyVolumeLive(
        config rawConfig: RemoteAFPProxyConfig,
        password: String? = nil,
        p2pAudience: AFPP2PAudience = .localLANOnly,
        guestReadOnly: Bool = true,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none
    ) async -> (volume: SharedVolumeConfig, volumeID: UInt16?) {
        let vol = saveNewProxyVolume(
            config: rawConfig, password: password, p2pAudience: p2pAudience, guestReadOnly: guestReadOnly,
            legacyVolumeSizeCap: legacyVolumeSizeCap
        )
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

    /// Adds a bridged volume to the settings and its password to the Keychain. The caller shares it
    /// on a server that is running.
    private func saveNewProxyVolume(
        config rawConfig: RemoteAFPProxyConfig,
        password: String?,
        p2pAudience: AFPP2PAudience,
        guestReadOnly: Bool,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none
    ) -> SharedVolumeConfig {
        let sanitized = rawConfig.withoutSecrets()
        let vol = SharedVolumeConfig(
            name: sanitized.effectiveDisplayName,
            path: sanitized.formattedURL(includeCredentials: false),
            kind: .remoteAFP,
            p2pAudience: p2pAudience,
            isReadOnly: sanitized.isReadOnly,
            legacyVolumeSizeCap: legacyVolumeSizeCap,
            remoteAFPConfig: sanitized,
            guestReadOnly: guestReadOnly
        )
        let effectivePassword = password ?? rawConfig.password
        if !sanitized.isGuest, let effectivePassword, !effectivePassword.isEmpty {
            proxyVolumePasswords[vol.id] = effectivePassword
            GUIKeychain.saveProxyVolumePassword(effectivePassword, account: vol.id.uuidString)
        }
        errorMessage = ""
        volumes.append(vol)
        selectedVolumeIndex = Int32(volumes.count - 1)
        persistConfig()
        return vol
    }

    /// Update an existing bridged Remote AFP-over-TCP volume (persisting password changes in Keychain
    /// and re-registering the live proxy volume if AppleShare is running).
    func updateProxyVolume(
        id: UUID,
        config rawConfig: RemoteAFPProxyConfig,
        password: String?,
        keepExistingPassword: Bool,
        p2pAudience: AFPP2PAudience,
        guestReadOnly: Bool
    ) {
        guard let idx = volumes.firstIndex(where: { $0.id == id }) else { return }
        let sanitized = rawConfig.withoutSecrets()
        let previousName = renameShare(at: idx, to: sanitized.effectiveDisplayName)
        volumes[idx].path = sanitized.formattedURL(includeCredentials: false)
        volumes[idx].kind = .remoteAFP
        volumes[idx].isReadOnly = sanitized.isReadOnly
        volumes[idx].p2pAudience = p2pAudience
        volumes[idx].guestReadOnly = guestReadOnly
        volumes[idx].remoteAFPConfig = sanitized

        if sanitized.isGuest {
            proxyVolumePasswords.removeValue(forKey: id)
            GUIKeychain.deleteProxyVolumePassword(account: id.uuidString)
        } else if let password, !password.isEmpty {
            proxyVolumePasswords[id] = password
            GUIKeychain.saveProxyVolumePassword(password, account: id.uuidString)
        } else if !keepExistingPassword {
            proxyVolumePasswords.removeValue(forKey: id)
            GUIKeychain.deleteProxyVolumePassword(account: id.uuidString)
        }
        let updated = volumes[idx]
        persistConfig()

        guard isRunning, let core = serverCore else {
            dropPeerOverrides(of: previousName)
            return
        }
        let effectiveRO = effectiveReadOnly(for: updated)
        let guestAllowed = allowGuest
        let oldVID = liveVolumeIDs.removeValue(forKey: id)
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.serverCore != nil else {
                self.dropPeerOverrides(of: previousName)
                return
            }
            if let oldVID {
                self.liveVolumeMeta.remove(volumeID: oldVID)
                await core.removeVolume(volumeID: oldVID)
            }
            self.dropPeerOverrides(of: previousName)
            await self.registerLiveVolume(updated, on: core, effectiveReadOnly: effectiveRO, guestAllowed: guestAllowed)
        }
    }

    /// Add a shared folder from the UI. When AppleShare is already running, registers the
    /// volume live on `AFPServerCore` without restarting the server.
    func addVolume(url: URL) {
        let name = url.lastPathComponent.isEmpty ? "Shared" : url.lastPathComponent
        let resolvedPath = url.isFileURL ? url.path : url.absoluteString
        addVolume(name: name, path: resolvedPath)
    }

    /// Add a classic Mac disk image (`.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`, `.hfv`,
    /// Disk Copy 4.2, or NDIF) as a live read-only AFP volume. Automatically validates the image
    /// and adopts its HFS Master Directory Block volume name when `explicitName` is nil/blank.
    @discardableResult
    func addDiskImage(url: URL, explicitName: String? = nil) -> Bool {
        let resolvedPath = url.isFileURL ? url.path : url.absoluteString
        return addDiskImage(path: resolvedPath, explicitName: explicitName)
    }

    /// Add a classic Mac disk image by path as a live read-only AFP volume.
    @discardableResult
    func addDiskImage(path: String, explicitName: String? = nil) -> Bool {
        guard !volumes.contains(where: { $0.path == path }) else { return false }
        let probedName: String
        switch probeDiskImageVolumeName(at: path) {
        case .success(let detectedName):
            probedName = detectedName
            errorMessage = ""
        case .failure(let error):
            errorMessage = PlatinumForm.friendlyError(error)
            return false
        }
        let trimmedOverride = explicitName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = trimmedOverride.isEmpty ? probedName : trimmedOverride
        let vol = SharedVolumeConfig(
            name: resolvedName,
            path: path,
            kind: .diskImage,
            isReadOnly: true
        )
        volumes.append(vol)
        selectedVolumeIndex = Int32(volumes.count - 1)
        persistConfig()
        if isRunning, let core = serverCore {
            let guestAllowed = allowGuest
            Task { @MainActor [weak self] in
                guard let self, self.serverCore != nil else { return }
                await self.registerLiveVolume(vol, on: core, effectiveReadOnly: true, guestAllowed: guestAllowed)
            }
        }
        return true
    }

    /// Handle an OS drag-and-drop URL dropped onto **Settings → AppleShare**:
    /// adds directories as shared folders and supported disk image files as read-only AFP volumes.
    /// Returns `true` if the dropped URL was recognized and handled.
    @discardableResult
    func addDroppedURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if validateSharedFolderPath(url.path) {
            addVolume(url: url)
            return true
        }
        if isDiskImageFilePath(url.path) {
            return addDiskImage(url: url)
        }
        return false
    }

    /// Add a shared folder or disk image by display name and backend path (native filesystem path
    /// or browser File System Access `fsa://` handle). Registers it live on `AFPServerCore`
    /// when AppleShare is running.
    func addVolume(
        name rawName: String,
        path: String,
        isReadOnly: Bool = false,
        kind: AFPSharedVolumeKind = .folder
    ) {
        if kind == .diskImage {
            _ = addDiskImage(path: path, explicitName: rawName)
            return
        }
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
        let vol = SharedVolumeConfig(name: name, path: path, kind: .folder, isReadOnly: isReadOnly)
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

    /// Add a shared folder or disk image asynchronously (used by MCP live `add_volume` action),
    /// registering it immediately on the running `AFPServerCore` when active.
    @discardableResult
    func addVolumeLive(
        name: String,
        path: String,
        kind: AFPSharedVolumeKind = .folder,
        isReadOnly: Bool = false,
        p2pAudience: AFPP2PAudience = .localLANOnly,
        isTimeMachineTarget: Bool = false,
        quotaMegabytes: UInt64? = nil,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none,
        autoRestoreTypeCreator: Bool = false,
        guestReadOnly: Bool = true
    ) async -> (volume: SharedVolumeConfig, volumeID: UInt16?)? {
        guard !volumes.contains(where: { $0.path == path }) else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if kind == .diskImage {
            switch probeDiskImageVolumeName(at: path) {
            case .success(let detectedName):
                resolvedName = trimmed.isEmpty ? detectedName : trimmed
            case .failure(let error):
                errorMessage = PlatinumForm.friendlyError(error)
                return nil
            }
        } else {
            guard validateSharedFolderPath(path) else {
                errorMessage = "Folder does not exist: \(path)"
                return nil
            }
            let fallback = URL(fileURLWithPath: path).lastPathComponent
            resolvedName = trimmed.isEmpty ? (fallback.isEmpty ? "Shared" : fallback) : trimmed
        }

        let effectiveRO = (kind == .diskImage) ? true : isReadOnly
        let vol = SharedVolumeConfig(
            name: resolvedName.isEmpty ? "Shared" : resolvedName,
            path: path,
            kind: kind,
            p2pAudience: p2pAudience,
            isReadOnly: effectiveRO,
            isTimeMachineTarget: (kind == .diskImage) ? false : (isTimeMachineTarget && !effectiveRO),
            quotaMegabytes: (kind == .diskImage) ? nil : quotaMegabytes,
            legacyVolumeSizeCap: legacyVolumeSizeCap,
            autoRestoreTypeCreator: autoRestoreTypeCreator,
            guestReadOnly: guestReadOnly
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
        if removed.isRemoteAFP {
            proxyVolumePasswords.removeValue(forKey: removed.id)
            GUIKeychain.deleteProxyVolumePassword(account: removed.id.uuidString)
        }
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

    /// Finds a volume by the ID that ``activeVolumeSnapshots()`` gives it, or by name when there is no ID.
    /// Names can occur twice, so an unknown ID finds nothing.
    private func volumeIndex(volumeID: UInt16?, name: String?) -> Int? {
        if let volumeID {
            guard serverCore == nil else {
                guard let id = liveVolumeIDs.first(where: { $0.value == volumeID })?.key else { return nil }
                return volumes.firstIndex { $0.id == id }
            }
            let index = Int(volumeID) - 1
            return volumes.indices.contains(index) ? index : nil
        }
        guard let name else { return nil }
        return volumes.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Remove a shared folder by `volumeID` or `name` (used by MCP `remove_volume`).
    @discardableResult
    func removeVolumeLive(volumeID: UInt16? = nil, name: String? = nil) async -> Bool {
        if (isRunning || isStarting) && volumes.count <= 1 {
            return false
        }
        guard let idx = volumeIndex(volumeID: volumeID, name: name) else { return false }
        let removed = volumes.remove(at: idx)
        if removed.isRemoteAFP {
            proxyVolumePasswords.removeValue(forKey: removed.id)
            GUIKeychain.deleteProxyVolumePassword(account: removed.id.uuidString)
        }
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

    /// Renames a share and takes along what is set for single peers, which is kept by share name.
    /// A name that another share has is numbered.
    ///
    /// - Returns: The old name if it changed. Pass it to ``dropPeerOverrides(of:)`` once the running
    ///   server uses the new name, so that no peer gets the share's default access in between.
    private func renameShare(at index: Int, to wanted: String) -> String? {
        let old = volumes[index].name
        let base = wanted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, base != old else { return nil }
        let taken = Set(volumes.indices.filter { $0 != index }.map { volumes[$0].name.lowercased() })
        var name = base
        var number = 2
        while taken.contains(name.lowercased()) {
            name = "\(base.prefix(24)) \(number)"
            number += 1
        }
        guard name != old else { return nil }
        p2pManagerProvider?()?.trustStore.copyShareOverrides(from: old, to: name)
        volumes[index].name = name
        return old
    }

    /// Removes what was set for single peers under a share name that is no longer used.
    private func dropPeerOverrides(of name: String?) {
        guard let name else { return }
        if !volumes.contains(where: { $0.name == name }) {
            p2pManagerProvider?()?.trustStore.removeShareOverrides(shareName: name)
        }
        onPeerOverridesMoved?()
    }

    /// The name typed in the Shared Folder dialog, until the field is left. Applying each keystroke
    /// would rename the share, on the server too, to every name on the way.
    @State var volumeNameDraft: (volumeID: UUID, name: String)?

    func commitVolumeNameDraft() {
        guard let draft = volumeNameDraft else { return }
        volumeNameDraft = nil
        guard let index = volumes.firstIndex(where: { $0.id == draft.volumeID }) else { return }
        updateVolume(at: index, name: draft.name)
    }

    /// Update a shared folder's name, per-folder read-only flag, guest access, P2P audience, Time Machine
    /// target toggle, and/or volume quota. Persists config and forwards the live update directly
    /// to the running `AFPServerCore`.
    func updateVolume(
        at index: Int,
        name: String? = nil,
        isReadOnly: Bool? = nil,
        p2pAudience: AFPP2PAudience? = nil,
        isTimeMachineTarget: Bool? = nil,
        quotaMegabytes: UInt64?? = nil,
        guestReadOnly: Bool? = nil
    ) {
        guard index >= 0, index < volumes.count else { return }
        let isImage = volumes[index].isDiskImage
        let previousName = name.flatMap { renameShare(at: index, to: $0) }
        if let isReadOnly { volumes[index].isReadOnly = isImage ? true : isReadOnly }
        if let p2pAudience { volumes[index].p2pAudience = p2pAudience }
        if let guestReadOnly { volumes[index].guestReadOnly = guestReadOnly }
        if let isTimeMachineTarget { volumes[index].isTimeMachineTarget = isImage ? false : isTimeMachineTarget }
        if let quotaMegabytes {
            volumes[index].quotaMegabytes = isImage ? nil : ((quotaMegabytes ?? 0) > 0 ? quotaMegabytes : nil)
        }
        let updated = volumes[index]
        persistConfig()
        defer { dropPeerOverrides(of: previousName) }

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
        let access = self.access(for: updated)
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

    /// Update a shared folder asynchronously by `volumeID` or `name` (used by MCP `update_volume`).
    @discardableResult
    func updateVolumeLive(
        volumeID: UInt16? = nil,
        name: String? = nil,
        newName: String? = nil,
        isReadOnly: Bool? = nil,
        p2pAudience: AFPP2PAudience? = nil,
        isTimeMachineTarget: Bool? = nil,
        quotaMegabytes: UInt64?? = nil,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap? = nil,
        autoRestoreTypeCreator: Bool? = nil,
        guestReadOnly: Bool? = nil
    ) async -> Bool {
        guard let idx = volumeIndex(volumeID: volumeID, name: name) else { return false }
        let isImage = volumes[idx].isDiskImage
        let previousName = newName.flatMap { renameShare(at: idx, to: $0) }
        if let isReadOnly { volumes[idx].isReadOnly = isImage ? true : isReadOnly }
        if let p2pAudience { volumes[idx].p2pAudience = p2pAudience }
        if let guestReadOnly { volumes[idx].guestReadOnly = guestReadOnly }
        if let isTimeMachineTarget { volumes[idx].isTimeMachineTarget = isImage ? false : isTimeMachineTarget }
        if let quotaMegabytes {
            volumes[idx].quotaMegabytes = isImage ? nil : ((quotaMegabytes ?? 0) > 0 ? quotaMegabytes : nil)
        }
        if let legacyVolumeSizeCap { volumes[idx].legacyVolumeSizeCap = legacyVolumeSizeCap }
        if let autoRestoreTypeCreator {
            volumes[idx].autoRestoreTypeCreator = volumes[idx].kind == .folder && autoRestoreTypeCreator
        }
        let updated = volumes[idx]
        persistConfig()

        guard isRunning, let core = serverCore, let vid = liveVolumeIDs[updated.id] else {
            dropPeerOverrides(of: previousName)
            return true
        }
        let effectiveRO = effectiveReadOnly(for: updated)
        liveVolumeMeta.set(
            volumeID: vid,
            name: updated.name,
            defaultAudience: updated.p2pAudience,
            isReadOnly: effectiveRO
        )
        dropPeerOverrides(of: previousName)
        let access = self.access(for: updated)
        let effectiveTM = updated.isTimeMachineTarget && !effectiveRO
        let quotaUpdate: UInt64?? = quotaMegabytes != nil ? .some(updated.quotaMegabytes) : nil
        return await core.updateVolume(
            volumeID: vid,
            name: updated.name,
            isReadOnly: effectiveRO,
            access: access,
            isTimeMachineTarget: effectiveTM,
            quotaMegabytes: quotaUpdate,
            legacyVolumeSizeCap: legacyVolumeSizeCap,
            autoRestoreTypeCreator: autoRestoreTypeCreator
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
                access: access(for: vol),
                isTimeMachineTarget: vol.isTimeMachineTarget && !effectiveRO,
                quotaMegabytes: (vol.isDiskImage || vol.isRemoteAFP) ? nil : vol.quotaMegabytes,
                isDiskImage: vol.isDiskImage,
                isRemoteAFP: vol.isRemoteAFP,
                remoteAFPConfig: vol.remoteAFPConfig?.withoutSecrets(),
                legacyVolumeSizeCap: vol.legacyVolumeSizeCap,
                autoRestoreTypeCreator: vol.autoRestoreTypeCreator
            )
        }
    }

    /// How the server was last started, for ``restart(availableInterfaces:useXPC:)``.
    private var runOptions = (enableAppleTalk: true, allowEphemeralPort: false)

    func start(
        availableInterfaces: [String],
        useXPC: Bool = false,
        enableAppleTalk: Bool = true,
        allowEphemeralPort: Bool = false
    ) {
        guard !isRunning, !isStarting else { return }
        let useInterface = enableAppleTalk && !isTCPOnly
        runOptions = (useInterface, allowEphemeralPort)
        errorMessage = ""
        broadcastFeedback = ""

        guard !volumes.isEmpty else {
            errorMessage = "Add at least one folder to share before starting AppleShare."
            return
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        let useAppleTalk: Bool
        if useInterface && !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
            useAppleTalk = true
        } else if useInterface, let first = validInterfaces.first {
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
        if let account = SharingAccounts.firstMissingPassword(
            [(name: trimmedUser, password: authPassword)]
                + additionalUsers.map { (name: $0.username, password: $0.password) }
        ) {
            errorMessage = SharingAccounts.missingPasswordMessage(account: account, service: "AppleShare")
            return
        }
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
        runToken &+= 1
        if persistStop {
            autoStart = false
            persistConfig()
        }
        let core = serverCore
        let running = serverTask
        running?.cancel()
        serverTask = nil
        if core != nil || running != nil {
            let earlier = pendingStop
            pendingStop = Task {
                await earlier?.value
                await core?.stop()
                await running?.value
            }
        }
        resetRunState()
        statusMessage = "AppleShare is off."
    }

    /// Stops the server and starts it again with the options it was started with.
    func restart(availableInterfaces: [String], useXPC: Bool = false) {
        stop(persistStop: false)
        start(
            availableInterfaces: availableInterfaces, useXPC: useXPC,
            enableAppleTalk: runOptions.enableAppleTalk, allowEphemeralPort: runOptions.allowEphemeralPort
        )
    }

    /// Clears what is shown and kept about a running server.
    func resetRunState() {
        let hadServer = serverCore != nil
        serverCore = nil
        liveVolumeIDs.removeAll()
        liveVolumeMeta.reset([:])
        if hadServer { onServerStateChanged?(nil) }
        isStarting = false
        isRunning = false
        startedAt = nil
        boundInterface = ""
        boundAddress = ""
        boundTCPAddress = ""
        boundTCPPort = 0
        slpActive = false
        connectedSessions = []
        connectedClients = 0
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
