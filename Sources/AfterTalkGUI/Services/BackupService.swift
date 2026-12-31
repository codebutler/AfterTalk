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
            } else {
                GUIKeychain.saveLoginPassword(value, account: serverKey)
            }
        case .volumePassword:
            if value.isEmpty {
                GUIKeychain.deleteVolumePassword(account: serverKey)
            } else {
                GUIKeychain.saveVolumePassword(value, account: serverKey)
            }
        }
    }

    func removeAll(serverKey: String) throws {
        GUIKeychain.deleteLoginPassword(account: serverKey)
        GUIKeychain.deleteVolumePassword(account: serverKey)
    }
}

@MainActor
private final class WeakBackupServiceBox {
    weak var service: BackupService?
}

@MainActor
final class BackupService {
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

    // MARK: - Add / Edit Target Modal State

    @State var showTargetModal: Bool = false
    var isEditingTargetModal: Bool = false
    @State var showAdvancedTargetOptions: Bool = false
    @State var targetModalError: String = ""

    /// Cached per-job snapshots for demo mode & instant selection switching.
    private var cachedSnapshotsByJobID: [String: [AFPBackupSnapshotManifest]] = [:]
    private var isDemoMode: Bool = false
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
        guard idx >= 0, idx < jobStatuses.count else {
            clearDraft()
            selectedSnapshots = []
            selectedSnapshotIndex = -1
            return
        }
        let job = jobStatuses[idx].job
        loadDraft(from: job)
        loadSnapshotsForSelectedJob()
    }

    func addBlankTarget(defaultInterface: String) {
        isDemoMode = false
        errorMessage = ""
        let jobID = UUID().uuidString
        let job = AFPBackupJobConfig(
            id: jobID,
            name: "Vintage Mac",
            transport: AFPBackupTransportConfig(
                transportType: "tcp",
                host: "192.168.1.50",
                port: 548,
                interface: defaultInterface.isEmpty ? nil : defaultInterface
            ),
            isGuest: true,
            username: "",
            volumeName: "Macintosh HD",
            remoteSubpath: "/",
            destinationPath: Self.defaultDestination(name: "Vintage-Mac", jobID: jobID),
            interval: .daily,
            enabled: true,
            maxSnapshotsToKeep: 14
        )
        upsertAndSelect(job: job, password: nil)
    }

    func addTarget(from saved: SavedServer) {
        isDemoMode = false
        errorMessage = ""
        let jobID = UUID().uuidString
        let vol = saved.lastVolume
        let displayName = vol.isEmpty ? saved.name : "\(saved.name) — \(vol)"
        let job = AFPBackupJobConfig(
            id: jobID,
            name: displayName,
            transport: AFPBackupTransportConfig(
                transportType: saved.transportType,
                host: saved.host,
                port: saved.port,
                interface: saved.interface,
                savedServerKey: saved.key
            ),
            isGuest: saved.isGuest,
            username: saved.username,
            volumeName: vol,
            remoteSubpath: "/",
            destinationPath: Self.defaultDestination(name: saved.name, jobID: jobID),
            interval: .daily,
            enabled: true,
            maxSnapshotsToKeep: 14
        )
        upsertAndSelect(job: job, password: nil)
    }

    func saveDraftChanges() {
        isDemoMode = false
        guard !draftJobID.isEmpty else { return }
        let nameTrim = Self.trimASCII(draftName)
        let hostTrim = Self.trimASCII(draftHost)
        let destTrim = Self.trimASCII(draftDestinationPath)
        guard !nameTrim.isEmpty else {
            errorMessage = "Target name cannot be empty."
            return
        }
        guard !hostTrim.isEmpty else {
            errorMessage = "Server address cannot be empty."
            return
        }
        guard !destTrim.isEmpty else {
            errorMessage = "Destination folder cannot be empty."
            return
        }

        let txIdx = max(0, min(Int(draftTransportIndex), Self.transportKeys.count - 1))
        let txKey = Self.transportKeys[txIdx]
        let parsedPort = UInt16(Self.trimASCII(draftPort)) ?? 548
        let intIdx = max(0, min(Int(draftIntervalIndex), Self.intervalCases.count - 1))
        let interval = Self.intervalCases[intIdx]
        let keepTrim = Self.trimASCII(draftKeepCount)
        let keepValue: Int? = keepTrim.isEmpty ? nil : Int(keepTrim).flatMap { $0 > 0 ? $0 : nil }
        let ifaceTrim = Self.trimASCII(draftInterface)
        let subTrim = Self.trimASCII(draftRemoteSubpath)

        let existingCreatedAt = jobStatuses.first(where: { $0.job.id == draftJobID })?.job.createdAt ?? Date()
        let updated = AFPBackupJobConfig(
            id: draftJobID,
            name: nameTrim,
            transport: AFPBackupTransportConfig(
                transportType: txKey,
                host: hostTrim,
                port: parsedPort,
                interface: ifaceTrim.isEmpty ? nil : ifaceTrim,
                savedServerKey: draftSavedServerKey
            ),
            isGuest: draftIsGuest,
            username: Self.trimASCII(draftUsername),
            volumeName: Self.trimASCII(draftVolumeName),
            remoteSubpath: subTrim.isEmpty ? "/" : subTrim,
            destinationPath: destTrim,
            interval: interval,
            enabled: draftEnabled,
            maxSnapshotsToKeep: keepValue,
            includeSystemFolders: draftIncludeSystemFolders,
            createdAt: existingCreatedAt
        )

        errorMessage = ""
        let pwToStore: String? = draftIsGuest ? nil : (draftPassword.isEmpty ? nil : draftPassword)
        upsertAndSelect(job: updated, password: pwToStore)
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
        PlatformBridge.chooseExportDirectoryAsync(
            title: "Choose Backup Destination Folder",
            prompt: "Choose"
        ) { [weak self] url in
            guard let self, let url else { return }
            self.draftDestinationPath = url.path
            if !self.showTargetModal {
                self.saveDraftChanges()
            }
        }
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
            draftSavedServerKey = nil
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
        let trimmedSub = Self.trimASCII(sel.job.remoteSubpath)
        showAdvancedTargetOptions = (!trimmedSub.isEmpty && trimmedSub != "/")
            || sel.job.includeSystemFolders
            || !sel.job.enabled
        showTargetModal = true
    }

    func applySavedServerToTargetModal(_ saved: SavedServer) {
        draftSavedServerKey = saved.key
        draftTransportIndex = Int32(Self.transportKeys.firstIndex(of: saved.transportType.lowercased()) ?? 0)
        draftHost = saved.host
        draftPort = "\(saved.port)"
        draftInterface = saved.interface ?? ""
        draftIsGuest = saved.isGuest
        draftUsername = saved.username
        draftPassword = ""
        if !isEditingTargetModal || Self.trimASCII(draftVolumeName).isEmpty {
            draftVolumeName = saved.lastVolume
        }
        if !isEditingTargetModal || Self.trimASCII(draftName).isEmpty {
            let vol = saved.lastVolume
            draftName = vol.isEmpty ? saved.name : "\(saved.name) — \(vol)"
        }
        if !isEditingTargetModal || Self.trimASCII(draftDestinationPath).isEmpty {
            draftDestinationPath = Self.defaultDestination(name: saved.name, jobID: draftJobID)
        }
        targetModalError = ""
    }

    func selectCustomServerInTargetModal(defaultInterface: String) {
        draftSavedServerKey = nil
        if draftInterface.isEmpty {
            draftInterface = defaultInterface
        }
        targetModalError = ""
    }

    @discardableResult
    func saveTargetModal() -> Bool {
        let nameTrim = Self.trimASCII(draftName)
        let hostTrim = Self.trimASCII(draftHost)
        let destTrim = Self.trimASCII(draftDestinationPath)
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

        if draftJobID.isEmpty {
            draftJobID = UUID().uuidString
        }

        let txIdx = max(0, min(Int(draftTransportIndex), Self.transportKeys.count - 1))
        let txKey = Self.transportKeys[txIdx]
        let parsedPort = UInt16(Self.trimASCII(draftPort)) ?? 548
        let intIdx = max(0, min(Int(draftIntervalIndex), Self.intervalCases.count - 1))
        let interval = Self.intervalCases[intIdx]
        let keepTrim = Self.trimASCII(draftKeepCount)
        let keepValue: Int? = keepTrim.isEmpty ? nil : Int(keepTrim).flatMap { $0 > 0 ? $0 : nil }
        let ifaceTrim = Self.trimASCII(draftInterface)
        let subTrim = Self.trimASCII(draftRemoteSubpath)

        let existingCreatedAt = jobStatuses.first(where: { $0.job.id == draftJobID })?.job.createdAt ?? Date()
        let updated = AFPBackupJobConfig(
            id: draftJobID,
            name: nameTrim,
            transport: AFPBackupTransportConfig(
                transportType: txKey,
                host: hostTrim,
                port: parsedPort,
                interface: ifaceTrim.isEmpty ? nil : ifaceTrim,
                savedServerKey: draftSavedServerKey
            ),
            isGuest: draftIsGuest,
            username: Self.trimASCII(draftUsername),
            volumeName: Self.trimASCII(draftVolumeName),
            remoteSubpath: subTrim.isEmpty ? "/" : subTrim,
            destinationPath: destTrim,
            interval: interval,
            enabled: draftEnabled,
            maxSnapshotsToKeep: keepValue,
            includeSystemFolders: draftIncludeSystemFolders,
            createdAt: existingCreatedAt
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

    private func openAFPSession(
        for job: AFPBackupJobConfig,
        credentials: AFPBackupCredentials
    ) async throws -> AFPSession {
        let tx = job.transport
        let lowerTx = tx.transportType.lowercased()
        let selectionTransport: ServerSelection.Transport
        let netTransport: NetworkTransport

        switch lowerTx {
        case "ethertalk":
            guard let addr = try? AddressParser.parseAddress(tx.host) else {
                throw AFPBackupError.invalidConfiguration("Invalid AppleTalk address '\(tx.host)'.")
            }
            let iface = tx.interface ?? appStateRef?.links.defaultInterface ?? "en0"
            selectionTransport = .etherTalk(interface: iface, address: addr)
            netTransport = .etherTalk(interface: iface)
        case "ltoudp":
            guard let addr = try? AddressParser.parseAddress(tx.host) else {
                throw AFPBackupError.invalidConfiguration("Invalid AppleTalk address '\(tx.host)'.")
            }
            let parsed = tx.interface.flatMap { LToUDPConstants.parseSpec($0) }
            let group = parsed?.group ?? LToUDPConstants.defaultMulticastGroup
            let port = parsed?.port ?? LToUDPConstants.defaultPort
            selectionTransport = .ltoUDP(group: group, port: port, address: addr)
            netTransport = .ltoUDP(group: group, port: port)
        case "tashtalk":
            guard let addr = try? AddressParser.parseAddress(tx.host) else {
                throw AFPBackupError.invalidConfiguration("Invalid AppleTalk address '\(tx.host)'.")
            }
            let dev = tx.interface ?? ""
            selectionTransport = .tashTalk(device: dev, address: addr)
            netTransport = .tashTalk(device: dev)
        case "aurp":
            guard let addr = try? AddressParser.parseAddress(tx.host) else {
                throw AFPBackupError.invalidConfiguration("Invalid AppleTalk address '\(tx.host)'.")
            }
            guard let parsed = tx.interface.flatMap({ AURPConstants.parseSpec($0) }) else {
                throw AFPBackupError.invalidConfiguration("Invalid AURP peer '\(tx.interface ?? "")'.")
            }
            selectionTransport = .aurp(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort,
                address: addr
            )
            netTransport = .aurp(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort
            )
        default:
            selectionTransport = .tcp(host: tx.host, port: tx.port)
            netTransport = .tcp(host: tx.host, port: tx.port)
        }

        let selection = ServerSelection(name: job.name, transport: selectionTransport)
        let localNode: UInt8 = tx.localNode ?? UInt8(appStateRef?.links.localNode ?? "1") ?? 1
        let useXPC: Bool = {
            guard let appState = appStateRef else { return false }
            if case .etherTalk(let iface, _) = selectionTransport {
                return appState.shouldUseHelper(forInterface: iface)
            }
            return false
        }()

        let afpTransport = PlatformBridge.makeAFPTransport(
            for: selection,
            localNode: localNode,
            useXPC: useXPC
        )

        // A password given for this run wins over the stored one.
        let password = credentials.password.flatMap { $0.isEmpty ? nil : $0 }
            ?? PasswordSlots.login.password(forLinked: job)
        let session = AFPSession(
            config: AFPSessionConfig(
                transport: netTransport,
                username: job.isGuest ? nil : job.username,
                password: job.isGuest ? nil : password,
                initialVolume: nil,
                readOnly: true
            ),
            transport: afpTransport
        )
        try await session.connect()
        if job.isGuest || Self.trimASCII(job.username).isEmpty {
            try await session.loginGuest()
        } else {
            try await session.login(username: job.username, password: password ?? "")
        }
        return session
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

    func removeJob(id: String) async {
        let removed = await manager.listJobs().first { $0.id == id }
        await manager.removeJob(id: id)
        if let removed {
            PasswordSlots.login.forgetOwnPassword(of: removed)
        }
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
                self.selectedSnapshots = snaps
                self.selectedSnapshotIndex = snaps.isEmpty ? -1 : 0
            }
        }
    }

    private func loadDraft(from job: AFPBackupJobConfig) {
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
        draftSavedServerKey = nil
    }

    // MARK: - Deterministic Demo Seeding (Screenshot QA)

    func seedDemo() {
        let now = Date()
        isDemoMode = true
        isSchedulerRunning = true
        errorMessage = ""

        let quadraJob = AFPBackupJobConfig(
            id: "demo-quadra-800",
            name: "Quadra 800 — Macintosh HD",
            transport: AFPBackupTransportConfig(
                transportType: "ethertalk",
                host: "65280.88.250",
                port: 548,
                interface: "en0"
            ),
            isGuest: false,
            username: "alex",
            volumeName: "Macintosh HD",
            remoteSubpath: "/",
            destinationPath: "/Users/Shared/Vintage Backups/Quadra 800",
            interval: .daily,
            enabled: true,
            maxSnapshotsToKeep: 14,
            createdAt: now.addingTimeInterval(-86_400 * 14)
        )

        let g4Job = AFPBackupJobConfig(
            id: "demo-powermac-g4",
            name: "Power Mac G4 — Studio HD",
            transport: AFPBackupTransportConfig(
                transportType: "tcp",
                host: "192.168.1.54",
                port: 548
            ),
            isGuest: false,
            username: "akira",
            volumeName: "Studio HD",
            remoteSubpath: "/Projects",
            destinationPath: "/Users/Shared/Vintage Backups/Power Mac G4",
            interval: .hourly,
            enabled: true,
            maxSnapshotsToKeep: 24,
            createdAt: now.addingTimeInterval(-86_400 * 10)
        )

        let se30Job = AFPBackupJobConfig(
            id: "demo-se30",
            name: "Macintosh SE/30 — Internal 40MB",
            transport: AFPBackupTransportConfig(
                transportType: "ethertalk",
                host: "65280.226.254",
                port: 548,
                interface: "en0"
            ),
            isGuest: true,
            username: "",
            volumeName: "Internal 40MB",
            remoteSubpath: "/",
            destinationPath: "/Users/Shared/Vintage Backups/Macintosh SE-30",
            interval: .daily,
            enabled: true,
            maxSnapshotsToKeep: 7,
            createdAt: now.addingTimeInterval(-86_400 * 21)
        )

        let quadraSnaps: [AFPBackupSnapshotManifest] = [
            AFPBackupSnapshotManifest(
                id: "2026-12-28_180012",
                jobID: quadraJob.id,
                jobName: quadraJob.name,
                serverName: "Quadra 800",
                volumeName: "Macintosh HD",
                remoteSubpath: "/",
                contentSubdirectory: "Macintosh HD",
                snapshotPath: "/Users/Shared/Vintage Backups/Quadra 800/2026-12-28_180012",
                previousSnapshotID: "2026-12-27_180008",
                startedAt: now.addingTimeInterval(-7_240),
                completedAt: now.addingTimeInterval(-7_212),
                durationSeconds: 28.4,
                status: .completed,
                filesCopied: 14,
                filesSkipped: 1_284,
                directoriesCreated: 96,
                bytesTransferred: 4_820_992,
                totalLogicalBytes: 312_480_120,
                errors: [],
                entries: []
            ),
            AFPBackupSnapshotManifest(
                id: "2026-12-27_180008",
                jobID: quadraJob.id,
                jobName: quadraJob.name,
                serverName: "Quadra 800",
                volumeName: "Macintosh HD",
                remoteSubpath: "/",
                contentSubdirectory: "Macintosh HD",
                snapshotPath: "/Users/Shared/Vintage Backups/Quadra 800/2026-12-27_180008",
                previousSnapshotID: "2026-12-26_180005",
                startedAt: now.addingTimeInterval(-93_660),
                completedAt: now.addingTimeInterval(-93_641),
                durationSeconds: 19.2,
                status: .completed,
                filesCopied: 6,
                filesSkipped: 1_278,
                directoriesCreated: 96,
                bytesTransferred: 1_452_032,
                totalLogicalBytes: 308_120_440,
                errors: [],
                entries: []
            ),
            AFPBackupSnapshotManifest(
                id: "2026-12-26_180005",
                jobID: quadraJob.id,
                jobName: quadraJob.name,
                serverName: "Quadra 800",
                volumeName: "Macintosh HD",
                remoteSubpath: "/",
                contentSubdirectory: "Macintosh HD",
                snapshotPath: "/Users/Shared/Vintage Backups/Quadra 800/2026-12-26_180005",
                previousSnapshotID: nil,
                startedAt: now.addingTimeInterval(-180_220),
                completedAt: now.addingTimeInterval(-180_010),
                durationSeconds: 210.5,
                status: .completed,
                filesCopied: 1_284,
                filesSkipped: 0,
                directoriesCreated: 96,
                bytesTransferred: 308_120_440,
                totalLogicalBytes: 308_120_440,
                errors: [],
                entries: []
            ),
        ]

        let g4Snaps: [AFPBackupSnapshotManifest] = [
            AFPBackupSnapshotManifest(
                id: "2026-12-28_210004",
                jobID: g4Job.id,
                jobName: g4Job.name,
                serverName: "Power Mac G4",
                volumeName: "Studio HD",
                remoteSubpath: "/Projects",
                contentSubdirectory: "Studio HD",
                snapshotPath: "/Users/Shared/Vintage Backups/Power Mac G4/2026-12-28_210004",
                previousSnapshotID: nil,
                startedAt: now.addingTimeInterval(-3_680),
                completedAt: now.addingTimeInterval(-3_622),
                durationSeconds: 58.1,
                status: .completed,
                filesCopied: 22,
                filesSkipped: 618,
                directoriesCreated: 44,
                bytesTransferred: 18_432_000,
                totalLogicalBytes: 842_900_000,
                errors: [],
                entries: []
            ),
        ]

        let se30Snaps: [AFPBackupSnapshotManifest] = [
            AFPBackupSnapshotManifest(
                id: "2026-12-25_091502",
                jobID: se30Job.id,
                jobName: se30Job.name,
                serverName: "Macintosh SE/30",
                volumeName: "Internal 40MB",
                remoteSubdirectoryPlaceholder: nil,
                remoteSubpath: "/",
                contentSubdirectory: "Internal 40MB",
                snapshotPath: "/Users/Shared/Vintage Backups/Macintosh SE-30/2026-12-25_091502",
                previousSnapshotID: nil,
                startedAt: now.addingTimeInterval(-306_120),
                completedAt: now.addingTimeInterval(-306_000),
                durationSeconds: 120.0,
                status: .completed,
                filesCopied: 412,
                filesSkipped: 0,
                directoriesCreated: 29,
                bytesTransferred: 34_603_008,
                totalLogicalBytes: 34_603_008,
                errors: [],
                entries: []
            ),
        ]

        let g4Progress = AFPBackupProgress(
            jobID: g4Job.id,
            jobName: g4Job.name,
            phase: .backingUp,
            filesScanned: 642,
            filesProcessed: 428,
            totalFiles: 642,
            filesCopied: 18,
            filesSkipped: 410,
            bytesTransferred: 9_437_184,
            totalBytesToTransfer: 14_680_064,
            currentFile: "Layouts/Newsletter-Dec99.qxd"
        )

        let quadraStatus = AFPBackupHealthEvaluator.evaluate(
            job: quadraJob,
            snapshots: quadraSnaps,
            isRunning: false,
            activeProgress: nil,
            lastError: nil,
            now: now
        )
        let g4Status = AFPBackupHealthEvaluator.evaluate(
            job: g4Job,
            snapshots: g4Snaps,
            isRunning: true,
            activeProgress: g4Progress,
            lastError: nil,
            now: now
        )
        let se30Status = AFPBackupHealthEvaluator.evaluate(
            job: se30Job,
            snapshots: se30Snaps,
            isRunning: false,
            activeProgress: nil,
            lastError: nil,
            now: now
        )

        cachedSnapshotsByJobID = [
            quadraJob.id: quadraSnaps,
            g4Job.id: g4Snaps,
            se30Job.id: se30Snaps,
        ]
        jobStatuses = [quadraStatus, g4Status, se30Status]
        overdueCount = jobStatuses.filter { $0.health == .overdue }.count
        runningCount = 1
        selectedJobIndex = 0
        loadDraft(from: quadraJob)
        selectedSnapshots = quadraSnaps
        selectedSnapshotIndex = 0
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

    private static func trimASCII(_ text: String) -> String {
        let isSpace: (Character) -> Bool = { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
        var start = text.startIndex
        while start < text.endIndex, isSpace(text[start]) {
            start = text.index(after: start)
        }
        var end = text.endIndex
        while end > start, isSpace(text[text.index(before: end)]) {
            end = text.index(before: end)
        }
        return String(text[start..<end])
    }

    private static func sanitizeFolderSlug(_ raw: String) -> String {
        var out = ""
        for ch in raw {
            if ch == "/" || ch == "\\" || ch == ":" || ch == "\0" {
                out.append("-")
            } else {
                out.append(ch)
            }
        }
        let trimmed = trimASCII(out)
        return trimmed.isEmpty ? "Vintage-Mac" : trimmed
    }
}

private extension AFPBackupSnapshotManifest {
    // Convenience shim for demo seeding (ignores unused placeholder label).
    init(
        id: String,
        jobID: String,
        jobName: String,
        serverName: String,
        volumeName: String,
        remoteSubdirectoryPlaceholder: String?,
        remoteSubpath: String,
        contentSubdirectory: String,
        snapshotPath: String,
        previousSnapshotID: String?,
        startedAt: Date,
        completedAt: Date,
        durationSeconds: Double,
        status: AFPBackupSnapshotStatus,
        filesCopied: Int,
        filesSkipped: Int,
        directoriesCreated: Int,
        bytesTransferred: Int64,
        totalLogicalBytes: Int64,
        errors: [AFPBackupFileError],
        entries: [AFPBackupFileRecord]
    ) {
        _ = remoteSubdirectoryPlaceholder
        self.init(
            id: id,
            jobID: jobID,
            jobName: jobName,
            serverName: serverName,
            volumeName: volumeName,
            remoteSubpath: remoteSubpath,
            contentSubdirectory: contentSubdirectory,
            snapshotPath: snapshotPath,
            previousSnapshotID: previousSnapshotID,
            startedAt: startedAt,
            completedAt: completedAt,
            durationSeconds: durationSeconds,
            status: status,
            filesCopied: filesCopied,
            filesSkipped: filesSkipped,
            directoriesCreated: directoriesCreated,
            bytesTransferred: bytesTransferred,
            totalLogicalBytes: totalLogicalBytes,
            errors: errors,
            entries: entries
        )
    }
}
