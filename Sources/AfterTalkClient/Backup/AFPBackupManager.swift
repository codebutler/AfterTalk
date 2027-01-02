// AFPBackupManager.swift
// AfterTalkClient
//
// Persistent backup job store, health/overdue tracker, and lightweight async
// timer scheduler shared across AfterTalkCLI, AfterTalkGUI, and AfterTalkMCP.
//
// Scheduling uses structured Swift Tasks and `Task.sleep(for:)` — never blocking
// Swift's cooperative thread pool.

public import Foundation
import AFPProtocol
public import AFPSession
import AppleTalkCore
import Logging
import Shared
import Utilities

/// Closure that opens a connected, logged-in `AFPSession` for a backup job.
///
/// Injectable so tests can supply loopback transports, GUI can use
/// `PlatformBridge.makeAFPTransport`, and CLI/MCP use ``AFPBackupManager/sessionOpener(factory:)``.
public typealias AFPBackupSessionOpener = @Sendable (
    _ job: AFPBackupJobConfig,
    _ credentials: AFPBackupCredentials
) async throws -> AFPSession

/// Manages scheduled and on-demand incremental AFP pull-backups for vintage Macs.
public actor AFPBackupManager {
    private let logger = Logger(label: "com.codebutler.aftertalk.backup.manager")

    private let configURL: URL?
    /// The folder that keeps the ``AFPBackupJobConfig/lastUsedDestination`` of jobs that are not saved themselves.
    private let destinationNotes: URL?
    private let credentialsStore: (any CredentialStoring)?
    /// Passwords by job ID that no store keeps, such as those in the daemon's settings. They last as long as the manager.
    private var unsavedCredentials: [String: AFPBackupCredentials] = [:]
    private let sessionOpener: AFPBackupSessionOpener
    private let pollInterval: Duration

    private struct RunningBackup {
        let token: UUID
        let task: Task<AFPBackupSnapshotManifest, any Error>
    }

    private var jobs: [AFPBackupJobConfig] = []
    private var jobsRevision: UInt64 = 0
    /// Which version of the job list is on disk.
    private let savedRevision = Locked<UInt64>(0)
    private var snapshotCache: [String: [AFPBackupSnapshotManifest]] = [:]
    private var lastErrors: [String: String] = [:]
    private var activeProgress: [String: AFPBackupProgress] = [:]
    private var runningTasks: [String: RunningBackup] = [:]

    /// When the scheduler may try a job again after runs that did not finish.
    private var retries: [String: (failures: Int, notBefore: Date)] = [:]

    private var schedulerTask: Task<Void, Never>?
    private var _isSchedulerRunning: Bool = false
    /// Set by ``shutDown()``. No backup starts after that.
    private var isShutDown = false
    private var observer: (@Sendable (AFPBackupManagerSnapshot) -> Void)?

    /// Creates a backup manager.
    ///
    /// - Parameters:
    ///   - configURL: Optional JSON file for persisting configured jobs (`nil` for ephemeral/in-memory).
    ///   - destinationNotes: Optional folder for notes on which folders had backups. For jobs that come from a command
    ///     line or the daemon's settings at every start, so that they stop too when their disk is missing.
    ///   - credentialsStore: Optional credential store for saved server secrets. Without one, the passwords of a job
    ///     are kept in memory.
    ///   - pollInterval: How often the background scheduler wakes to check due jobs (default 30 seconds).
    ///   - sessionOpener: Optional custom AFP session opener. Defaults to the native transport opener on macOS/Linux.
    public init(
        configURL: URL? = nil,
        destinationNotes: URL? = nil,
        credentialsStore: (any CredentialStoring)? = nil,
        pollInterval: Duration = .seconds(30),
        sessionOpener: AFPBackupSessionOpener? = nil
    ) {
        self.configURL = configURL
        self.destinationNotes = destinationNotes
        self.credentialsStore = credentialsStore
        self.pollInterval = pollInterval
        self.sessionOpener = sessionOpener ?? Self.defaultSessionOpener
        if let configURL {
            self.jobs = Self.loadJobsSync(from: configURL)
        }
    }

    /// Default persistent config URL for desktop/CLI installs (`Application Support/AfterTalkGUI/backups.json` on macOS,
    /// `~/.config/aftertalk/backups.json` on Linux).
    public static func defaultConfigURL() -> URL {
        #if os(macOS)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("AfterTalkGUI", isDirectory: true)
            .appendingPathComponent("backups.json")
        #else
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("aftertalk", isDirectory: true)
            .appendingPathComponent("backups.json")
        #endif
    }

    /// Where the command line and the daemon remember the folders that had backups.
    public static func defaultDestinationNotes() -> URL {
        defaultConfigURL().deletingLastPathComponent().appendingPathComponent("backup-destinations", isDirectory: true)
    }

    /// Registers a reactive state observer invoked whenever jobs, snapshots, progress, or scheduler state change.
    public func setObserver(_ observer: (@Sendable (AFPBackupManagerSnapshot) -> Void)?) {
        self.observer = observer
    }

    /// Whether the automatic backup scheduler loop is currently active.
    public var isSchedulerRunning: Bool {
        _isSchedulerRunning
    }

    // MARK: - Job CRUD

    /// Returns all configured backup targets.
    public func listJobs() -> [AFPBackupJobConfig] {
        jobs
    }

    /// Adds or updates a backup target (matched by `job.id`) and persists to disk.
    @discardableResult
    public func upsertJob(
        _ job: AFPBackupJobConfig,
        credentials: AFPBackupCredentials? = nil
    ) async throws -> AFPBackupJobConfig {
        guard !job.name.trimmingASCIIWhitespace().isEmpty else {
            throw AFPBackupError.invalidConfiguration("Backup target name cannot be empty.")
        }
        guard !job.transport.host.trimmingASCIIWhitespace().isEmpty else {
            throw AFPBackupError.invalidConfiguration("Server host or AppleTalk address cannot be empty.")
        }
        guard !job.destinationPath.trimmingASCIIWhitespace().isEmpty else {
            throw AFPBackupError.invalidConfiguration("Destination folder path cannot be empty.")
        }

        // Passwords are for the server and user they were given for. Those of a saved server belong to that server.
        func account(_ job: AFPBackupJobConfig) -> [String] {
            let transport = job.transport
            return [transport.transportType, transport.host, String(transport.port), transport.interface ?? "", job.username]
        }
        if let old = jobs.first(where: { $0.id == job.id }), account(old) != account(job) {
            unsavedCredentials.removeValue(forKey: job.id)
            if let credentialsStore {
                // Also when the target is linked to a saved server now: it can have a password of its own from before.
                var unlinked = old
                unlinked.transport.savedServerKey = nil
                do {
                    try credentialsStore.removeAll(serverKey: unlinked.credentialKey)
                } catch {
                    throw AFPBackupError.invalidConfiguration(
                        "The password of the earlier server could not be removed: \(error.localizedDescription)")
                }
            }
        }
        if let credentials { keep(credentials, for: job) }

        var job = job
        let hadBackups = await hadBackups(in: job.destinationPath, ofJobID: job.id)
        if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
            job.sourceChangedAt = jobs[idx].source == job.source ? jobs[idx].sourceChangedAt : Date()
            job.lastUsedDestination = hadBackups ? job.destinationPath : jobs[idx].lastUsedDestination
            jobs[idx] = job
        } else {
            if hadBackups { job.lastUsedDestination = job.destinationPath }
            jobs.append(job)
        }
        retries.removeValue(forKey: job.id)

        do {
            try await persistJobs()
        } catch {
            notifyObserver()
            throw AFPBackupError.jobsNotSaved(error.localizedDescription)
        }
        let manifests = await AFPBackupEngine.listSnapshots(in: job.destinationPath, jobID: job.id)
        if jobs.contains(where: { $0.id == job.id }) {
            snapshotCache[job.id] = manifests
        }
        notifyObserver()
        return job
    }

    /// Removes a configured backup target (does NOT delete existing local snapshots on disk).
    ///
    /// - Returns: Whether there was one with that ID.
    @discardableResult
    public func removeJob(id: String) async -> Bool {
        let isKnown = jobs.contains { $0.id == id }
        let note = jobs.first { $0.id == id }.flatMap { destinationNote($0.destinationPath, ofJobID: id) }
        cancelBackup(jobID: id)
        if let removed = jobs.first(where: { $0.id == id }),
           removed.transport.savedServerKey == nil {
            try? credentialsStore?.removeAll(serverKey: removed.credentialKey)
        }
        unsavedCredentials.removeValue(forKey: id)
        jobs.removeAll { $0.id == id }
        if let note { try? await AFPBackupDiskIO.run { try FileManager.default.removeItem(at: note) } }
        snapshotCache.removeValue(forKey: id)
        lastErrors.removeValue(forKey: id)
        retries.removeValue(forKey: id)
        activeProgress.removeValue(forKey: id)
        do {
            try await persistJobs()
        } catch {
            logger.error("The list of backups could not be saved: \(error.localizedDescription)")
        }
        notifyObserver()
        return isKnown
    }

    // MARK: - Snapshot & Status Inspection

    /// Refreshes on-disk snapshot manifests for all configured jobs.
    public func refreshSnapshots() async {
        let currentJobs = jobs
        for job in currentJobs {
            let snaps = await AFPBackupEngine.listSnapshots(in: job.destinationPath, jobID: job.id)
            if jobs.contains(where: { $0.id == job.id }) {
                snapshotCache[job.id] = snaps
            }
        }
        notifyObserver()
    }

    /// Lists all snapshots for a configured job ID (refreshes from disk).
    public func listSnapshots(forJobID jobID: String) async throws -> [AFPBackupSnapshotManifest] {
        guard let job = jobs.first(where: { $0.id == jobID }) else {
            throw AFPBackupError.jobNotFound(jobID)
        }
        let snaps = await AFPBackupEngine.listSnapshots(in: job.destinationPath, jobID: job.id)
        if jobs.contains(where: { $0.id == jobID }) {
            snapshotCache[jobID] = snaps
        }
        return snaps
    }

    /// Builds a complete manager snapshot including health and overdue warnings for every job.
    public func snapshot(now: Date = Date()) -> AFPBackupManagerSnapshot {
        let statuses: [AFPBackupJobStatus] = jobs.map { job in
            AFPBackupHealthEvaluator.evaluate(
                job: job,
                snapshots: snapshotCache[job.id] ?? [],
                isRunning: runningTasks[job.id] != nil,
                activeProgress: activeProgress[job.id],
                lastError: lastErrors[job.id],
                now: now
            )
        }
        let overdueCount = statuses.filter { $0.health == .overdue }.count
        let runningCount = statuses.filter(\.isRunning).count
        return AFPBackupManagerSnapshot(
            isSchedulerRunning: _isSchedulerRunning,
            jobs: statuses,
            overdueCount: overdueCount,
            runningCount: runningCount,
            updatedAt: now
        )
    }

    // MARK: - Scheduler Lifecycle

    /// Starts the lightweight async backup scheduler loop.
    public func startScheduler() {
        guard !_isSchedulerRunning else { return }
        _isSchedulerRunning = true
        isShutDown = false
        notifyObserver()

        let interval = pollInterval
        schedulerTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshSnapshots()
            while !Task.isCancelled {
                await self.runDueJobsIfNeeded()
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    break
                }
            }
        }
    }

    /// Stops the scheduler loop and cancels any in-flight scheduled backups.
    public func stopScheduler() {
        _isSchedulerRunning = false
        schedulerTask?.cancel()
        schedulerTask = nil
        for (_, running) in runningTasks {
            running.task.cancel()
        }
        runningTasks.removeAll()
        activeProgress.removeAll()
        notifyObserver()
    }

    /// Stops the scheduler and every backup, and returns when they have cleaned up: an unfinished snapshot is gone
    /// and the server knows that the session is over. For a program that is about to end.
    public func shutDown() async {
        isShutDown = true
        let tasks = runningTasks.values.map(\.task)
        stopScheduler()
        for task in tasks { _ = await task.result }
    }

    /// Checks every enabled scheduled job and triggers backups that are due.
    func runDueJobsIfNeeded(now: Date = Date()) async {
        // A run can take hours, so the time moves on from job to job.
        let clock = ContinuousClock()
        let began = clock.now
        var current: Date { now.addingTimeInterval(began.duration(to: clock.now) / .seconds(1)) }
        let candidates = jobs.filter { $0.enabled && $0.interval.intervalSeconds != nil }
        for job in candidates {
            if Task.isCancelled { break }
            guard runningTasks[job.id] == nil else { continue }
            // The list may have been changed during an earlier run.
            guard jobs.contains(job), let cadence = job.interval.intervalSeconds else { continue }

            let now = current
            let lastSuccess = job.lastSuccess(in: snapshotCache[job.id] ?? [], now: now)
            let isDue: Bool
            if let lastSuccess {
                isDue = now.timeIntervalSince(lastSuccess) >= cadence
            } else {
                // This source was never backed up -> due immediately when scheduler runs.
                isDue = true
            }

            // No wait is longer than the cadence. One that looks longer began before the clock was set back.
            if let retry = retries[job.id], now < retry.notBefore,
               retry.notBefore.timeIntervalSince(now) <= cadence + AFPBackupJobConfig.clockTolerance { continue }

            if isDue {
                // A run can take longer than the wait after it, so that wait begins when the run ends.
                do {
                    let manifest = try await runBackupNow(jobID: job.id)
                    if manifest.status.countsAsSuccess {
                        retries.removeValue(forKey: job.id)
                    } else if manifest.status == .cancelled {
                        waitForNextTurn(jobID: job.id, cadence: cadence, now: current)
                    } else {
                        delayRetry(jobID: job.id, cadence: cadence, now: current)
                    }
                } catch is CancellationError {
                    waitForNextTurn(jobID: job.id, cadence: cadence, now: current)
                } catch {
                    delayRetry(jobID: job.id, cadence: cadence, now: current)
                    logger.warning("Scheduled backup failed for '\(job.name)': \(error.localizedDescription)")
                }
            }
        }
    }

    /// After a run that the user cancelled, who does not want it back a minute later. When the scheduler itself
    /// stops, the job stays due.
    private func waitForNextTurn(jobID: String, cadence: Double, now: Date) {
        guard !Task.isCancelled else { return }
        retries[jobID] = (failures: 0, notBefore: now.addingTimeInterval(cadence))
    }

    private func delayRetry(jobID: String, cadence: Double, now: Date) {
        let failures = (retries[jobID]?.failures ?? 0) + 1
        retries[jobID] = (failures, now.addingTimeInterval(Self.retryDelay(afterFailures: failures, cadence: cadence)))
    }

    /// The seconds to wait after a number of failed runs in a row: longer after each one, up to an hour, so a Mac
    /// that is switched off is not called at every poll.
    public static func retryDelay(afterFailures failures: Int, cadence: Double) -> Double {
        min(60 * pow(2, Double(min(max(failures, 1) - 1, 6))), 3_600, cadence)
    }

    // MARK: - Manual / On-Demand Execution

    /// Runs an immediate incremental backup for a configured job.
    @discardableResult
    public func runBackupNow(
        jobID: String,
        dryRun: Bool = false,
        credentials: AFPBackupCredentials? = nil,
        progress: (@Sendable (AFPBackupProgress) -> Void)? = nil
    ) async throws -> AFPBackupSnapshotManifest {
        guard let job = jobs.first(where: { $0.id == jobID }) else {
            throw AFPBackupError.jobNotFound(jobID)
        }
        guard runningTasks[jobID] == nil else {
            throw AFPBackupError.jobAlreadyRunning(job.name)
        }
        // "Back Up All" goes on to its next job when one is stopped.
        guard !isShutDown else { throw CancellationError() }

        let resolvedCreds = resolveCredentials(for: job, override: credentials)
        let opener = sessionOpener
        let runToken = UUID()

        let task = Task<AFPBackupSnapshotManifest, any Error> { [weak self] in
            let weakManager = self
            let reportProgress: @Sendable (AFPBackupProgress) -> Void = { prog in
                progress?(prog)
                if let weakManager {
                    Task { await weakManager.recordProgress(prog, runToken: runToken) }
                }
            }

            reportProgress(AFPBackupProgress(
                jobID: job.id,
                jobName: job.name,
                phase: .connecting
            ))

            let session = try await opener(job, resolvedCreds)
            return try await Self.loggingOut(of: session) {
                try await AFPBackupEngine.runBackup(
                    session: session,
                    config: job,
                    volumePassword: resolvedCreds.volumePassword,
                    dryRun: dryRun,
                    progress: reportProgress
                )
            }
        }

        runningTasks[jobID] = RunningBackup(token: runToken, task: task)
        lastErrors.removeValue(forKey: jobID)
        notifyObserver()

        do {
            let manifest = try await task.value
            let isCurrentRun = runningTasks[jobID]?.token == runToken
            if isCurrentRun {
                runningTasks.removeValue(forKey: jobID)
                activeProgress.removeValue(forKey: jobID)
            }
            // The destination may have been changed during the run.
            if !dryRun, let destination = jobs.first(where: { $0.id == jobID })?.destinationPath {
                let updated = await AFPBackupEngine.listSnapshots(in: destination, jobID: jobID)
                if jobs.contains(where: { $0.id == jobID && $0.destinationPath == destination }) {
                    snapshotCache[jobID] = updated
                }
            }
            if !dryRun, manifest.status.countsAsSuccess {
                await rememberDestination(job.destinationPath, ofJobID: jobID)
            }
            if isCurrentRun && jobs.contains(where: { $0.id == jobID }) {
                if manifest.status == .failed {
                    lastErrors[jobID] = manifest.errors.first?.message ?? "Backup failed."
                } else {
                    lastErrors.removeValue(forKey: jobID)
                }
            }
            notifyObserver()
            return manifest
        } catch is CancellationError {
            if runningTasks[jobID]?.token == runToken {
                runningTasks.removeValue(forKey: jobID)
                activeProgress.removeValue(forKey: jobID)
            }
            notifyObserver()
            throw CancellationError()
        } catch {
            if runningTasks[jobID]?.token == runToken {
                runningTasks.removeValue(forKey: jobID)
                activeProgress.removeValue(forKey: jobID)
                if jobs.contains(where: { $0.id == jobID }) {
                    lastErrors[jobID] = error.localizedDescription
                }
            }
            notifyObserver()
            throw error
        }
    }

    /// Runs an ad-hoc one-shot incremental backup without adding it to the persisted job list.
    public func runAdHocBackup(
        config: AFPBackupJobConfig,
        credentials: AFPBackupCredentials = AFPBackupCredentials(),
        dryRun: Bool = false,
        progress: (@Sendable (AFPBackupProgress) -> Void)? = nil
    ) async throws -> AFPBackupSnapshotManifest {
        var config = config
        if UUID(uuidString: config.id) != nil {
            // The caller gave no ID and got a random one. Snapshots belong to a job ID, so the
            // next run needs the same one to find and prune them.
            config.id = AFPBackupJobConfig.stableID(
                transport: config.transport,
                username: config.isGuest ? "" : config.username,
                volumeName: config.volumeName,
                remoteSubpath: config.remoteSubpath,
                destinationPath: config.destinationPath
            )
        }
        progress?(AFPBackupProgress(
            jobID: config.id,
            jobName: config.name,
            phase: .connecting
        ))
        let resolvedCreds = resolveCredentials(for: config, override: credentials)
        let session = try await sessionOpener(config, resolvedCreds)
        return try await Self.loggingOut(of: session) { [config] in
            try await AFPBackupEngine.runBackup(
                session: session,
                config: config,
                volumePassword: resolvedCreds.volumePassword,
                dryRun: dryRun,
                progress: progress
            )
        }
    }

    /// Returns the result of `backUp` once the server knows that the session is over. A command that ended before
    /// would leave the Mac with a session until it times out (2 minutes, *Inside AppleTalk, 2nd Ed.*, Ch. 11).
    private static func loggingOut(
        of session: AFPSession,
        after backUp: @Sendable () async throws -> AFPBackupSnapshotManifest
    ) async throws -> AFPBackupSnapshotManifest {
        let result: Result<AFPBackupSnapshotManifest, any Error>
        do {
            result = .success(try await backUp())
        } catch {
            result = .failure(error)
        }
        // A cancelled task can't send requests, so another one does.
        await Task { await session.disconnect() }.value
        return try result.get()
    }

    /// Cancels the backup of `jobID` that runs now, and throws if there is none.
    public func cancelRunningBackup(jobID: String) throws {
        guard !cancelBackup(jobID: jobID) else { return }
        guard let job = jobs.first(where: { $0.id == jobID }) else { throw AFPBackupError.jobNotFound(jobID) }
        throw AFPBackupError.jobNotRunning(job.name)
    }

    /// Cancels an active backup run for `jobID`, if one is running.
    ///
    /// - Returns: Whether one was running.
    @discardableResult
    public func cancelBackup(jobID: String) -> Bool {
        guard let running = runningTasks.removeValue(forKey: jobID) else { return false }
        running.task.cancel()
        activeProgress.removeValue(forKey: jobID)
        // Also for a run that the user started by hand while the job was due: the next poll would start it again.
        if let cadence = jobs.first(where: { $0.id == jobID })?.interval.intervalSeconds {
            waitForNextTurn(jobID: jobID, cadence: cadence, now: Date())
        }
        notifyObserver()
        return true
    }

    // MARK: - Helpers

    private func recordProgress(_ prog: AFPBackupProgress, runToken: UUID) {
        guard runningTasks[prog.jobID]?.token == runToken else { return }
        activeProgress[prog.jobID] = prog
        notifyObserver()
    }

    /// The note that a job had backups in a folder. Each has a file of its own, so that several `aft` and daemon
    /// services can write at the same time, and can use the same job ID for different folders.
    private func destinationNote(_ path: String, ofJobID jobID: String) -> URL? {
        destinationNotes?.appendingPathComponent(AFPBackupJobConfig.hash(of: [jobID, path]))
    }

    private func hadBackups(in path: String, ofJobID jobID: String) async -> Bool {
        guard let note = destinationNote(path, ofJobID: jobID) else { return false }
        return (try? await AFPBackupDiskIO.run { FileManager.default.fileExists(atPath: note.path) }) ?? false
    }

    private func rememberDestination(_ path: String, ofJobID jobID: String) async {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }), jobs[index].lastUsedDestination != path else { return }
        jobs[index].lastUsedDestination = path
        do {
            if let note = destinationNote(path, ofJobID: jobID) {
                try await AFPBackupDiskIO.run {
                    try FileManager.default.createDirectory(
                        at: note.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(path.utf8).writeAtomicallyIfSupported(to: note)
                }
            }
            try await persistJobs()
        } catch {
            logger.error("The folder of the backup could not be remembered: \(error.localizedDescription)")
        }
    }

    private func notifyObserver() {
        guard let observer else { return }
        observer(snapshot())
    }

    /// Keeps the passwords that are given in the store, or in memory if there is no store or it refuses them.
    private func keep(_ credentials: AFPBackupCredentials, for job: AFPBackupJobConfig) {
        func isStored(_ password: String, _ kind: CredentialKind) -> Bool {
            guard let credentialsStore else { return false }
            do {
                try credentialsStore.set(password, serverKey: job.credentialKey, kind: kind)
                return true
            } catch {
                logger.warning("The password of '\(job.name)' could not be saved: \(error.localizedDescription)")
                return false
            }
        }
        var unsaved = unsavedCredentials[job.id] ?? AFPBackupCredentials()
        if let password = credentials.password {
            unsaved.password = isStored(password, .loginPassword) ? nil : password
        }
        if let password = credentials.volumePassword {
            unsaved.volumePassword = isStored(password, .volumePassword) ? nil : password
        }
        unsavedCredentials[job.id] = unsaved
    }

    private func resolveCredentials(
        for job: AFPBackupJobConfig,
        override: AFPBackupCredentials?
    ) -> AFPBackupCredentials {
        let unsaved = unsavedCredentials[job.id]
        var loginPW = override?.password.flatMap { $0.isEmpty ? nil : $0 } ?? unsaved?.password
        var volPW = override?.volumePassword.flatMap { $0.isEmpty ? nil : $0 } ?? unsaved?.volumePassword
        if (loginPW == nil || loginPW?.isEmpty == true), let store = credentialsStore {
            let stored = store.get(serverKey: job.credentialKey, kind: .loginPassword)
            if !stored.isEmpty { loginPW = stored }
        }
        if (volPW == nil || volPW?.isEmpty == true), let store = credentialsStore {
            let stored = store.get(serverKey: job.credentialKey, kind: .volumePassword)
            if !stored.isEmpty { volPW = stored }
        }
        return AFPBackupCredentials(password: loginPW, volumePassword: volPW)
    }

    /// Write the job list. Two quick edits may reach the disk queue in either order, so an older list never
    /// replaces a newer one.
    private func persistJobs() async throws {
        guard let configURL else { return }
        let snapshotJobs = jobs
        jobsRevision += 1
        let revision = jobsRevision
        let saved = savedRevision
        try await AFPBackupDiskIO.run {
            guard revision > saved.withLock({ $0 }) else { return }
            let dir = configURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshotJobs)
            try data.writeAtomicallyIfSupported(to: configURL)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: configURL.path
            )
            saved.withLock { $0 = revision }
        }
    }

    private static func loadJobsSync(from url: URL) -> [AFPBackupJobConfig] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = LossyJSONArray.decode(AFPBackupJobConfig.self, from: data, using: decoder)
        if decoded.unreadableCount > 0 {
            // The next save writes only the readable jobs, so keep the original.
            LossyJSONArray.keepOriginal(of: url)
        }
        return decoded.elements
    }

    // MARK: - Default Native AFP Session Opener

    private static let defaultSessionOpener: AFPBackupSessionOpener = { job, credentials in
        #if os(WASI)
        throw AFPBackupError.connectionFailed("Provide a custom sessionOpener on WASI.")
        #else
        try await sessionOpener(factory: makeServiceFactory(mode: .standalone))(job, credentials)
        #endif
    }

    #if !os(WASI)
    /// An opener that connects through `factory` and logs in as the job says.
    public static func sessionOpener(factory: any ServiceFactory) -> AFPBackupSessionOpener {
        { job, credentials in
            let settings = job.transport
            let endpoint: AFPServerEndpoint
            do {
                endpoint = try AFPServerEndpoint.resolve(
                    host: settings.host,
                    port: settings.port,
                    interface: settings.interface,
                    transport: settings.transportType.isEmpty ? "tcp" : settings.transportType
                )
            } catch {
                throw AFPBackupError.invalidConfiguration(error.localizedDescription)
            }
            let transport = try factory.createTransport(
                transport: endpoint.transport,
                serverAddress: endpoint.address,
                localNode: settings.localNode
            )
            let session = AFPSession(
                config: AFPSessionConfig(
                    transport: endpoint.transport,
                    username: job.isGuest ? nil : job.username,
                    password: job.isGuest ? nil : credentials.password,
                    initialVolume: nil,
                    readOnly: true
                ),
                transport: transport
            )
            return try await logIn(session, to: job, password: credentials.password)
        }
    }
    #endif

    /// Connects `session` and logs in as the job says. After an error it is closed: old servers have few places.
    public static func logIn(
        _ session: AFPSession, to job: AFPBackupJobConfig, password: String?
    ) async throws -> AFPSession {
        do {
            do {
                try await session.connect()
            } catch where !Task.isCancelled && !(error is CancellationError) {
                let reason = TCPConnectFailure.reason(of: error) ?? error.localizedDescription
                throw AFPBackupError.connectionFailed("\(job.transport.host): \(reason)")
            }
            if job.transport.transportType.lowercased() != "tcp", let wanted = job.transport.serverName {
                let name = await session.serverName
                guard name.caseInsensitiveCompare(wanted) == .orderedSame else {
                    throw AFPBackupError.connectionFailed(
                        "\u{201C}\(name)\u{201D} now has the address of \u{201C}\(wanted)\u{201D}. "
                            + "Connect to \u{201C}\(wanted)\u{201D} once from the Chooser, then back up again.")
                }
            }
            let method = job.transport.uam.flatMap(AFPLoginMethod.init(name:))
            if job.isGuest || job.username.trimmingASCIIWhitespace().isEmpty || method == .guest {
                try await session.loginGuest()
            } else if let method {
                try await session.login(method: method, username: job.username, password: password ?? "")
            } else {
                try await session.login(username: job.username, password: password ?? "")
            }
        } catch {
            await session.disconnect()
            throw error
        }
        return session
    }
}
