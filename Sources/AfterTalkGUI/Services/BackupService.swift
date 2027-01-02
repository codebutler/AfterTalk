// BackupService.swift
// AfterTalkGUI
//
// In-app Scheduled Incremental AFP Backup service wrapping `AFPBackupManager`
// from `AfterTalkClient`. Shares 100% of incremental scanning, change detection,
// dual-fork/FinderInfo preservation, manifest persistence, overdue health
// evaluation, and async scheduling with `AfterTalkCLI` and `AfterTalkMCP`.

import Foundation
import AFPProtocol
import AFPSession
import AfterTalkClient
import AppleTalkCore
import Shared
import SwiftImGui
import Utilities

/// Bridges `AfterTalkClient`'s `CredentialStoring` protocol to `AfterTalkGUI`'s `GUIKeychain`
/// for the passwords of targets that name their server themselves. A target linked to a saved server
/// reads its login password with `PasswordSlots`, because `serverKey` does not say which account it uses.
private struct GUIBackupCredentialStore: CredentialStoring {
    func get(serverKey: String, kind: CredentialKind) -> String {
        switch kind {
        case .loginPassword:
            guard serverKey.hasPrefix("backup://") else { return "" }
            return GUIKeychain.loadLoginPassword(account: serverKey) ?? ""
        case .volumePassword:
            return GUIKeychain.loadVolumePassword(account: serverKey) ?? ""
        }
    }

    func set(_ value: String, serverKey: String, kind: CredentialKind) throws {
        switch kind {
        case .loginPassword:
            if value.isEmpty {
                GUIKeychain.deleteLoginPassword(account: serverKey)
            } else if !GUIKeychain.saveLoginPassword(value, account: serverKey) {
                throw AFPBackupError.invalidConfiguration("The password could not be saved.")
            }
        case .volumePassword:
            if value.isEmpty {
                GUIKeychain.deleteVolumePassword(account: serverKey)
            } else if !GUIKeychain.saveVolumePassword(value, account: serverKey) {
                throw AFPBackupError.invalidConfiguration("The password could not be saved.")
            }
        }
    }

    func removeAll(serverKey: String) throws {
        GUIKeychain.deleteLoginPassword(account: serverKey)
        GUIKeychain.deleteVolumePassword(account: serverKey)
    }
}

/// Refers to the service without keeping it, for a callback that is made before the service is complete.
@MainActor
private final class WeakBackupServiceBox {
    weak var service: BackupService?
}

/// Runs the scheduled backups and keeps their settings.
@MainActor
final class BackupService: Sendable {
    let activityWindow = ActivityWindow(name: "backup_activity", title: "Backup Activity", otherNames: ["backups_activity"])

    private static let autoStartDefaultsKey = "AfterTalkGUI.BackupSchedulerAutoStart.v1"

    /// Shared core manager actor (all business logic lives in `AfterTalkClient`).
    let manager: AFPBackupManager

    // MARK: - Reactive UI State

    @State var isSchedulerRunning: Bool = false
    @State var jobStatuses: [AFPBackupJobStatus] = []
    @State var selectedJobIndex: Int32 = -1
    @State var selectedSnapshots: [AFPBackupSnapshotManifest] = []
    @State var selectedSnapshotIndex: Int32 = -1
    @State var overdueCount: Int = 0
    @State var runningCount: Int = 0
    @State var errorMessage: String = ""
    @State var autoStartScheduler: Bool = false

    // MARK: - Settings Draft Editor State (for currently selected target)

    @State var draftJobID: String = ""
    @State var draftName: String = ""
    @State var draftTransportIndex: Int32 = 0 // 0=TCP, 1=EtherTalk, 2=LToUDP, 3=TashTalk, 4=AURP
    @State var draftHost: String = ""
    @State var draftPort: String = "548"
    @State var draftInterface: String = ""
    @State var draftVolumeName: String = ""
    @State var draftRemoteSubpath: String = "/"
    @State var draftDestinationPath: String = ""
    @State var draftIntervalIndex: Int32 = 2 // 0=Manual, 1=Hourly, 2=Daily, 3=Weekly
    @State var draftKeepCount: String = "14"
    @State var draftEnabled: Bool = true
    @State var draftIsGuest: Bool = true
    @State var draftUsername: String = ""
    @State var draftPassword: String = ""
    @State var draftIncludeSystemFolders: Bool = false
    @State var draftSavedServerKey: String? = nil
    /// The name and zone of the saved AppleTalk server, which say where it is when its address has changed.
    var draftServerName: String?
    var draftServerZone: String?

    // MARK: - Add / Edit Target Modal State

    @State var showTargetModal: Bool = false
    var isEditingTargetModal: Bool = false
    @State var showAdvancedTargetOptions: Bool = false
    @State var targetModalError: String = ""

    /// Cached per-job snapshots for demo mode & instant selection switching.
    var cachedSnapshotsByJobID: [String: [AFPBackupSnapshotManifest]] = [:]
    var isDemoMode: Bool = false
    private weak var appStateRef: AppState?

    static let transportKeys: [String] = ["tcp", "ethertalk", "ltoudp", "tashtalk", "aurp"]
    static let transportLabels: [String] = ["TCP/IP", "AppleTalk (EtherTalk)", "LToUDP", "TashTalk", "AURP"]
    static let intervalCases: [AFPBackupScheduleInterval] = [.manual, .hourly, .daily, .weekly]
    static let intervalLabels: [String] = intervalCases.map(\.displayName)

    init() {
        self.autoStartScheduler = UserDefaults.standard.bool(forKey: Self.autoStartDefaultsKey)
        let configURL = AFPBackupManager.defaultConfigURL()
        let serviceBox = WeakBackupServiceBox()
        let opener: AFPBackupSessionOpener = { job, credentials in
            let svc = await MainActor.run { serviceBox.service }
            guard let svc else {
                throw AFPBackupError.connectionFailed("Backup service is unavailable.")
            }
            return try await svc.openAFPSession(for: job, credentials: credentials)
        }
        self.manager = AFPBackupManager(
            configURL: configURL,
            credentialsStore: GUIBackupCredentialStore(),
            pollInterval: .seconds(30),
            sessionOpener: opener
        )
        serviceBox.service = self

        Task { [weak self] in
            guard let self else { return }
            await self.manager.setObserver { [weak self] snap in
                Task { @MainActor [weak self] in
                    self?.applyManagerSnapshot(snap)
                }
            }
            await self.manager.refreshSnapshots()
            let initial = await self.manager.snapshot()
            self.applyManagerSnapshot(initial)
            if self.autoStartScheduler && !initial.jobs.isEmpty {
                await self.manager.startScheduler()
            }
        }
    }

    func attach(appState: AppState) {
        self.appStateRef = appState
    }

    var selectedJobStatus: AFPBackupJobStatus? {
        let idx = Int(selectedJobIndex)
        guard idx >= 0, idx < jobStatuses.count else { return nil }
        return jobStatuses[idx]
    }

    var selectedSnapshot: AFPBackupSnapshotManifest? {
        let idx = Int(selectedSnapshotIndex)
        guard idx >= 0, idx < selectedSnapshots.count else { return nil }
        return selectedSnapshots[idx]
    }

    var activeProgress: AFPBackupProgress? {
        if let sel = selectedJobStatus?.activeProgress {
            return sel
        }
        return jobStatuses.compactMap(\.activeProgress).first
    }

    var hasAnyRunning: Bool {
        runningCount > 0 || jobStatuses.contains(where: \.isRunning)
    }

    /// Compact 1-line summary for Settings header and Backup Activity header.
    var headerSubtitle: String {
        if let prog = activeProgress {
            return "\(prog.jobName): \(prog.phase.displayName) (\(prog.filesCopied) copied, \(prog.filesSkipped) unchanged)"
        }
        if jobStatuses.isEmpty {
            return "Configure vintage Mac AFP targets to create incremental local snapshots."
        }
        var parts: [String] = [PlatinumForm.plural(jobStatuses.count, "target")]
        if overdueCount > 0 {
            parts.append("\(overdueCount) overdue")
        }
        let newest = jobStatuses.compactMap(\.lastSuccessfulAt).max()
        if let newest {
            let ago = AFPBackupHealthEvaluator.formatElapsedBrief(max(0, Date().timeIntervalSince(newest)))
            parts.append("Last backup \(ago) ago")
        }
        return parts.joined(separator: ", ") + "."
    }

    // MARK: - Scheduler Control

    func startScheduler() {
        isDemoMode = false
        errorMessage = ""
        autoStartScheduler = true
        UserDefaults.standard.set(true, forKey: Self.autoStartDefaultsKey)
        Task { [manager] in
            await manager.startScheduler()
        }
    }

    func stopScheduler() {
        isDemoMode = false
        autoStartScheduler = false
        UserDefaults.standard.set(false, forKey: Self.autoStartDefaultsKey)
        Task { [manager] in
            await manager.stopScheduler()
        }
    }

    // MARK: - Target Management

    func selectJob(at index: Int32) {
        selectedJobIndex = index
        let idx = Int(index)
        // The draft belongs to the Add or Edit dialog while it is open.
        guard idx >= 0, idx < jobStatuses.count else {
            if !showTargetModal { clearDraft() }
            selectedSnapshots = []
            selectedSnapshotIndex = -1
            return
        }
        let job = jobStatuses[idx].job
        if !showTargetModal { loadDraft(from: job) }
        loadSnapshotsForSelectedJob()
    }

    func removeSelectedTarget() {
        isDemoMode = false
        guard let sel = selectedJobStatus else { return }
        let removeID = sel.job.id
        errorMessage = ""
        Task { [weak self] in
            guard let self else { return }
            await self.removeJob(id: removeID)
            let snap = await self.manager.snapshot()
            self.applyManagerSnapshot(snap)
        }
    }

    func chooseDestinationFolder() {
        let jobID = draftJobID
        PlatformBridge.chooseExportDirectoryAsync(
            title: "Choose Backup Destination Folder",
            prompt: "Choose"
        ) { [weak self] url in
            guard let url else { return }
            self?.applyChosenDestination(url, forDraft: jobID)
        }
    }

    /// Puts the chosen folder into the Add or Edit dialog. The folder panel does not block the app, so the dialog
    /// may be closed by now, or show another target; then the choice is dropped.
    func applyChosenDestination(_ url: URL, forDraft jobID: String) {
        guard showTargetModal, draftJobID == jobID else { return }
        draftDestinationPath = url.path
    }

    // MARK: - Add / Edit Target Modal Helpers

    func openAddTargetModal(savedServers: [SavedServer], defaultInterface: String) {
        isEditingTargetModal = false
        targetModalError = ""
        showAdvancedTargetOptions = false
        draftJobID = UUID().uuidString
        draftRemoteSubpath = "/"
        draftIntervalIndex = 2
        draftKeepCount = "14"
        draftEnabled = true
        draftIncludeSystemFolders = false
        draftPassword = ""

        if let first = savedServers.first {
            applySavedServerToTargetModal(first)
        } else {
            setSavedServer(nil)
            draftName = ""
            draftTransportIndex = 0
            draftHost = ""
            draftPort = "548"
            draftInterface = defaultInterface
            draftVolumeName = "Macintosh HD"
            draftDestinationPath = Self.defaultDestination(name: "Vintage-Mac", jobID: draftJobID)
            draftIsGuest = true
            draftUsername = ""
        }
        showTargetModal = true
    }

    func openEditTargetModal(at index: Int32? = nil) {
        if let index {
            selectJob(at: index)
        }
        guard let sel = selectedJobStatus else { return }
        loadDraft(from: sel.job)
        isEditingTargetModal = true
        targetModalError = ""
        let trimmedSub = sel.job.remoteSubpath.trimmingASCIIWhitespace()
        showAdvancedTargetOptions = (!trimmedSub.isEmpty && trimmedSub != "/")
            || sel.job.includeSystemFolders
            || !sel.job.enabled
        showTargetModal = true
    }

    func applySavedServerToTargetModal(_ saved: SavedServer) {
        setSavedServer(saved)
        draftTransportIndex = Int32(Self.transportKeys.firstIndex(of: saved.transportType.lowercased()) ?? 0)
        draftHost = saved.host
        draftPort = "\(saved.port)"
        draftInterface = saved.networkInterface ?? ""
        draftIsGuest = saved.isGuest
        draftUsername = saved.username
        draftPassword = ""
        if !isEditingTargetModal || draftVolumeName.trimmingASCIIWhitespace().isEmpty {
            draftVolumeName = saved.lastVolume
        }
        if !isEditingTargetModal || draftName.trimmingASCIIWhitespace().isEmpty {
            let vol = saved.lastVolume
            draftName = vol.isEmpty ? saved.name : "\(saved.name) — \(vol)"
        }
        if !isEditingTargetModal || draftDestinationPath.trimmingASCIIWhitespace().isEmpty {
            draftDestinationPath = Self.defaultDestination(name: saved.name, jobID: draftJobID)
        }
        targetModalError = ""
    }

    private func setSavedServer(_ saved: SavedServer?) {
        draftSavedServerKey = saved?.key
        draftServerName = saved.flatMap { $0.transportType == "tcp" ? nil : $0.name }
        draftServerZone = saved?.zone
    }

    func selectCustomServerInTargetModal(defaultInterface: String) {
        setSavedServer(nil)
        if draftInterface.isEmpty {
            draftInterface = defaultInterface
        }
        targetModalError = ""
    }

    @discardableResult
    func saveTargetModal() -> Bool {
        let nameTrim = draftName.trimmingASCIIWhitespace()
        let hostTrim = draftHost.trimmingASCIIWhitespace()
        let destTrim = draftDestinationPath.trimmingASCIIWhitespace()
        guard !nameTrim.isEmpty else {
            targetModalError = "Target name cannot be empty."
            return false
        }
        guard !hostTrim.isEmpty else {
            targetModalError = "Server address cannot be empty."
            return false
        }
        guard !destTrim.isEmpty else {
            targetModalError = "Destination folder cannot be empty."
            return false
        }
        let txIdx = max(0, min(Int(draftTransportIndex), Self.transportKeys.count - 1))
        let txKey = Self.transportKeys[txIdx]
        let portTrim = draftPort.trimmingASCIIWhitespace()
        let parsedPort = portTrim.isEmpty ? 548 : UInt16(portTrim) ?? 0
        // Only a TCP/IP address has a port that can be typed; a saved AppleTalk server has port 0.
        guard parsedPort > 0 || txKey != "tcp" else {
            targetModalError = "The port must be a number from 1 to 65535."
            return false
        }
        let keepTrim = draftKeepCount.trimmingASCIIWhitespace()
        let keepValue = Int(keepTrim)
        guard keepTrim.isEmpty || (keepValue ?? 0) > 0 else {
            targetModalError = "The number of snapshots to keep must be 1 or more. Leave it empty to keep all."
            return false
        }

        if draftJobID.isEmpty {
            draftJobID = UUID().uuidString
        }

        let intIdx = max(0, min(Int(draftIntervalIndex), Self.intervalCases.count - 1))
        let interval = Self.intervalCases[intIdx]
        let ifaceTrim = draftInterface.trimmingASCIIWhitespace()
        let subTrim = draftRemoteSubpath.trimmingASCIIWhitespace()

        let existing = jobStatuses.first { $0.job.id == draftJobID }?.job
        var transport = AFPBackupTransportConfig(
            transportType: txKey,
            host: hostTrim,
            port: parsedPort,
            interface: ifaceTrim.isEmpty ? nil : ifaceTrim,
            localNode: existing?.transport.localNode,
            savedServerKey: draftSavedServerKey,
            serverName: draftServerName,
            serverZone: draftServerZone
        )
        if let existing, existing.isGuest == draftIsGuest {
            // The dialog doesn't show the login method, which an AI assistant can have set. It may allow an
            // unencrypted password, so it is for this server only.
            var same = transport
            same.uam = existing.transport.uam
            if same == existing.transport { transport = same }
        }
        let updated = AFPBackupJobConfig(
            id: draftJobID,
            name: nameTrim,
            transport: transport,
            isGuest: draftIsGuest,
            username: draftUsername.trimmingASCIIWhitespace(),
            volumeName: draftVolumeName.trimmingASCIIWhitespace(),
            remoteSubpath: subTrim.isEmpty ? "/" : subTrim,
            destinationPath: destTrim,
            interval: interval,
            enabled: draftEnabled,
            maxSnapshotsToKeep: keepValue,
            includeSystemFolders: draftIncludeSystemFolders,
            createdAt: existing?.createdAt ?? Date()
        )

        targetModalError = ""
        errorMessage = ""
        let pwToStore: String? = draftIsGuest ? nil : (draftPassword.isEmpty ? nil : draftPassword)
        isDemoMode = false
        upsertAndSelect(job: updated, password: pwToStore)
        showTargetModal = false
        return true
    }

    // MARK: - Running Backups & Revealing Snapshots

    func backUpNow(jobID: String) {
        isDemoMode = false
        errorMessage = ""
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.manager.runBackupNow(jobID: jobID)
                self.loadSnapshotsForSelectedJob()
            } catch is CancellationError {
                // User cancelled cleanly
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func backUpAll() {
        isDemoMode = false
        errorMessage = ""
        let ids = jobStatuses.filter { !$0.isRunning }.map(\.job.id)
        guard !ids.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            for id in ids {
                do {
                    _ = try await self.manager.runBackupNow(jobID: id)
                } catch is CancellationError {
                    break
                } catch {
                    self.errorMessage = error.localizedDescription
                }
            }
            self.loadSnapshotsForSelectedJob()
        }
    }

    func cancelBackup(jobID: String) {
        Task { [manager] in
            await manager.cancelBackup(jobID: jobID)
        }
    }

    func refreshFromDisk() {
        guard !isDemoMode else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.manager.refreshSnapshots()
            self.loadSnapshotsForSelectedJob()
        }
    }

    func revealSelectedSnapshot() {
        guard let snap = selectedSnapshot else { return }
        PlatformBridge.revealInFileManager(URL(fileURLWithPath: snap.snapshotPath))
    }

    func openSelectedDestinationFolder() {
        guard let job = selectedJobStatus?.job else { return }
        let url = URL(fileURLWithPath: job.destinationPath, isDirectory: true)
        PlatformBridge.openURL(url)
    }

    // MARK: - AFP Session Opener (Cross-Platform via PlatformBridge)

    /// `job` with what its saved server says now: the name and network of an AppleTalk server.
    ///
    /// - Throws: When the job names another server than the saved one, which must not get that one's password.
    static func linked(_ job: AFPBackupJobConfig, to servers: [SavedServer]) throws -> AFPBackupJobConfig {
        guard let key = job.transport.savedServerKey, let saved = servers.first(where: { $0.key == key }) else {
            return job
        }
        var job = job
        let type = job.transport.transportType.lowercased()
        let isSame = type == saved.transportType && (type != "tcp"
            || job.transport.port == saved.port
            && job.transport.host.caseInsensitiveCompare(saved.host) == .orderedSame)
        guard isSame else {
            throw AFPBackupError.invalidConfiguration(
                "The address of this target is not the one of the saved server \u{201C}\(saved.name)\u{201D}.")
        }
        if type != "tcp" {
            job.transport.interface = saved.networkInterface
            job.transport.serverName = saved.name
            job.transport.serverZone = saved.zone
        }
        return job
    }

    /// Where the saved AppleTalk server of `job` is now. A Mac can get another number after each start.
    private func currentAddress(
        of job: AFPBackupJobConfig, on transport: ServerSelection.Transport, useXPC: Bool
    ) async throws -> AppleTalkAddress? {
        guard let name = job.transport.serverName, let interface = transport.network.appleTalkInterface else { return nil }
        let zone = job.transport.serverZone
        let network = AppleTalkToolTransportSpec(interface: interface, useXPC: useXPC)
        do {
            let found = try await withAppleTalkClient(
                network.makeDatagramIO(socket: AppleTalkNode.dynamicSockets.lowerBound), interface: interface,
                replySocket: AppleTalkNode.dynamicSockets.lowerBound
            ) { client in
                try await client.lookUp(object: name, type: "AFPServer", zone: zone ?? "*", timeout: .seconds(2))
            }
            return SavedServer.currentAddress(
                savedAs: job.transport.host, zone: zone,
                among: found.filter { $0.object.caseInsensitiveCompare(name) == .orderedSame }.map {
                    // Without a router, a Mac answers with "*" for the zone it was asked in.
                    (AppleTalkAddress(network: $0.network, node: $0.node, socket: $0.socket),
                     SavedServer.knownZone($0.zone) ?? zone)
                }
            )
        } catch {
            // Then the saved address is tried, and the server there has to say the right name.
            try Task.checkCancellation()
            return nil
        }
    }

    private func openAFPSession(
        for job: AFPBackupJobConfig,
        credentials: AFPBackupCredentials
    ) async throws -> AFPSession {
        let job = try Self.linked(job, to: appStateRef?.savedServerStore.servers ?? [])
        let tx = job.transport
        let lowerTx = tx.transportType.lowercased()
        var selectionTransport: ServerSelection.Transport

        switch lowerTx {
        case "ethertalk":
            guard let addr = try? AddressParser.parseAddress(tx.host) else {
                throw AFPBackupError.invalidConfiguration("Invalid AppleTalk address '\(tx.host)'.")
            }
            let iface = tx.interface ?? appStateRef?.links.defaultInterface ?? "en0"
            selectionTransport = .etherTalk(interface: iface, address: addr)
        case "ltoudp":
            guard let addr = try? AddressParser.parseAddress(tx.host) else {
                throw AFPBackupError.invalidConfiguration("Invalid AppleTalk address '\(tx.host)'.")
            }
            let parsed = tx.interface.flatMap { LToUDPConstants.parseSpec($0) }
            let group = parsed?.group ?? LToUDPConstants.defaultMulticastGroup
            let port = parsed?.port ?? LToUDPConstants.defaultPort
            selectionTransport = .ltoUDP(group: group, port: port, address: addr)
        case "tashtalk":
            guard let addr = try? AddressParser.parseAddress(tx.host) else {
                throw AFPBackupError.invalidConfiguration("Invalid AppleTalk address '\(tx.host)'.")
            }
            let dev = tx.interface ?? appStateRef?.links.tashTalkDevice ?? ""
            selectionTransport = .tashTalk(device: dev, address: addr)
        case "aurp":
            guard let addr = try? AddressParser.parseAddress(tx.host) else {
                throw AFPBackupError.invalidConfiguration("Invalid AppleTalk address '\(tx.host)'.")
            }
            guard let parsed = tx.interface.flatMap({ AURPConstants.parseSpec($0) }) else {
                throw AFPBackupError.invalidConfiguration("Invalid remote router '\(tx.interface ?? "")'.")
            }
            selectionTransport = .aurp(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort,
                address: addr
            )
        default:
            selectionTransport = .tcp(host: tx.host, port: tx.port)
        }

        let localNode: UInt8 = tx.localNode ?? UInt8(appStateRef?.links.localNode ?? "1") ?? 1
        let useXPC: Bool = {
            guard let appState = appStateRef else { return false }
            if case .etherTalk(let iface, _) = selectionTransport {
                return appState.shouldUseHelper(forInterface: iface)
            }
            return false
        }()

        if let address = try await currentAddress(of: job, on: selectionTransport, useXPC: useXPC) {
            selectionTransport = selectionTransport.to(address)
        }
        let selection = ServerSelection(name: job.name, transport: selectionTransport)
        let afpTransport = try PlatformBridge.makeAFPTransport(
            for: selection,
            localNode: localNode,
            useXPC: useXPC
        )

        // A password given for this run wins over the stored one.
        let password = credentials.password.flatMap { $0.isEmpty ? nil : $0 }
            ?? PasswordSlots.login.password(forLinked: job)
        let session = AFPSession(
            config: AFPSessionConfig(
                transport: selectionTransport.network,
                username: job.isGuest ? nil : job.username,
                password: job.isGuest ? nil : password,
                initialVolume: nil,
                readOnly: true
            ),
            transport: afpTransport
        )
        return try await AFPBackupManager.logIn(session, to: job, password: password)
    }

    // MARK: - State Sync Helpers

    /// Add or update a target. The password of a target linked to a saved server goes to the slot of
    /// its account; the manager would store it where every account of that server finds it.
    func upsertJob(
        _ job: AFPBackupJobConfig, credentials: AFPBackupCredentials?
    ) async throws -> AFPBackupJobConfig {
        guard job.transport.savedServerKey?.isEmpty == false else {
            return try await manager.upsertJob(job, credentials: credentials)
        }
        let job = try Self.linked(job, to: appStateRef?.savedServerStore.servers ?? [])
        let previous = await manager.listJobs().first { $0.id == job.id }
        let saved = try await manager.upsertJob(
            job, credentials: AFPBackupCredentials(volumePassword: credentials?.volumePassword)
        )
        if let previous, previous.username != job.username
            || previous.transport.savedServerKey != job.transport.savedServerKey {
            PasswordSlots.login.forgetOwnPassword(of: previous)
        }
        if let password = credentials?.password, !password.isEmpty, !job.isGuest,
           !PasswordSlots.login.store(password, forLinked: job) {
            throw AFPBackupError.invalidConfiguration("The password could not be saved.")
        }
        return saved
    }

    /// - Returns: Whether there was one with that ID.
    @discardableResult
    func removeJob(id: String) async -> Bool {
        let removed = await manager.listJobs().first { $0.id == id }
        await manager.removeJob(id: id)
        guard let removed else { return false }
        PasswordSlots.login.forgetOwnPassword(of: removed)
        return true
    }

    private func upsertAndSelect(job: AFPBackupJobConfig, password: String?) {
        let creds: AFPBackupCredentials? = password.map { AFPBackupCredentials(password: $0) }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.upsertJob(job, credentials: creds)
                let snap = await self.manager.snapshot()
                self.applyManagerSnapshot(snap)
                if let idx = self.jobStatuses.firstIndex(where: { $0.job.id == job.id }) {
                    self.selectJob(at: Int32(idx))
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Shows the manager's state. While the Add or Edit dialog is open, the draft belongs to the
    /// dialog and is left alone: Save writes it to the target that `draftJobID` names.
    func applyManagerSnapshot(_ snap: AFPBackupManagerSnapshot) {
        guard !isDemoMode else { return }
        let prevSelectedID = selectedJobStatus?.job.id
        let previousSnapshotID = selectedJobStatus?.lastSnapshot?.id

        isSchedulerRunning = snap.isSchedulerRunning
        jobStatuses = snap.jobs
        overdueCount = snap.overdueCount
        runningCount = snap.runningCount

        if let prevID = prevSelectedID,
           let newIdx = jobStatuses.firstIndex(where: { $0.job.id == prevID }) {
            selectedJobIndex = Int32(newIdx)
            if draftJobID != prevID, !showTargetModal {
                loadDraft(from: jobStatuses[newIdx].job)
            }
            // The scheduler has made a snapshot, which a failed backup can also leave.
            if jobStatuses[newIdx].lastSnapshot?.id != previousSnapshotID { loadSnapshotsForSelectedJob() }
        } else if !jobStatuses.isEmpty {
            selectedJobIndex = 0
            if !showTargetModal { loadDraft(from: jobStatuses[0].job) }
            loadSnapshotsForSelectedJob()
        } else {
            selectedJobIndex = -1
            if !showTargetModal { clearDraft() }
            selectedSnapshots = []
            selectedSnapshotIndex = -1
        }
    }

    private func loadSnapshotsForSelectedJob() {
        guard let sel = selectedJobStatus else {
            selectedSnapshots = []
            selectedSnapshotIndex = -1
            return
        }
        let jobID = sel.job.id
        if isDemoMode {
            let demoList = cachedSnapshotsByJobID[jobID] ?? []
            selectedSnapshots = demoList
            selectedSnapshotIndex = demoList.isEmpty ? -1 : 0
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let snaps = (try? await self.manager.listSnapshots(forJobID: jobID)) ?? []
            self.cachedSnapshotsByJobID[jobID] = snaps
            if self.selectedJobStatus?.job.id == jobID {
                // A new snapshot moves the others down, so the selection follows the snapshot.
                let selectedPath = self.selectedSnapshot?.snapshotPath
                let row = snaps.firstIndex { $0.snapshotPath == selectedPath }
                self.selectedSnapshots = snaps
                self.selectedSnapshotIndex = snaps.isEmpty ? -1 : Int32(row ?? 0)
            }
        }
    }

    func loadDraft(from job: AFPBackupJobConfig) {
        draftJobID = job.id
        draftName = job.name
        draftTransportIndex = Int32(Self.transportKeys.firstIndex(of: job.transport.transportType.lowercased()) ?? 0)
        draftHost = job.transport.host
        draftPort = "\(job.transport.port)"
        draftInterface = job.transport.interface ?? ""
        draftVolumeName = job.volumeName
        draftRemoteSubpath = job.remoteSubpath
        draftDestinationPath = job.destinationPath
        draftIntervalIndex = Int32(Self.intervalCases.firstIndex(of: job.interval) ?? 2)
        draftKeepCount = job.maxSnapshotsToKeep.map { "\($0)" } ?? ""
        draftEnabled = job.enabled
        draftIsGuest = job.isGuest
        draftUsername = job.username
        draftPassword = ""
        draftIncludeSystemFolders = job.includeSystemFolders
        draftSavedServerKey = job.transport.savedServerKey
        draftServerName = job.transport.serverName
        draftServerZone = job.transport.serverZone
    }

    private func clearDraft() {
        draftJobID = ""
        draftName = ""
        draftTransportIndex = 0
        draftHost = ""
        draftPort = "548"
        draftInterface = ""
        draftVolumeName = ""
        draftRemoteSubpath = "/"
        draftDestinationPath = ""
        draftIntervalIndex = 2
        draftKeepCount = "14"
        draftEnabled = true
        draftIsGuest = true
        draftUsername = ""
        draftPassword = ""
        draftIncludeSystemFolders = false
        setSavedServer(nil)
    }

    // MARK: - Pure Swift WASI-Safe Helpers

    /// Folder suggested for a new target. The start of its ID keeps two targets for the same server, or for
    /// servers with the same name, out of one folder.
    static func defaultDestination(name: String, jobID: String) -> String {
        defaultBackupBaseDirectory()
            .appendingPathComponent("\(sanitizeFolderSlug(name))-\(jobID.prefix(8))", isDirectory: true).path
    }

    static func defaultBackupBaseDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return docs.appendingPathComponent("AfterTalk Backups", isDirectory: true)
    }

    private static func sanitizeFolderSlug(_ raw: String) -> String {
        let out = raw.replacingScalars { $0 == "/" || $0 == "\\" || $0 == ":" || $0 == "\0" ? "-" : $0 }
        let trimmed = out.trimmingASCIIWhitespace()
        return trimmed.isEmpty ? "Vintage-Mac" : trimmed
    }
}
