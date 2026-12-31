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
/// `PlatformBridge.makeAFPTransport`, and CLI/MCP use `StandaloneServiceFactory`.
public typealias AFPBackupSessionOpener = @Sendable (
    _ job: AFPBackupJobConfig,
    _ credentials: AFPBackupCredentials
) async throws -> AFPSession

/// Manages scheduled and on-demand incremental AFP pull-backups for vintage Macs.
public actor AFPBackupManager {
    private let logger = Logger(label: "com.codebutler.aftertalk.backup.manager")

    private let configURL: URL?
    private let credentialsStore: (any CredentialStoring)?
    private let sessionOpener: AFPBackupSessionOpener
    private let pollInterval: Duration

    private struct RunningBackup {
        let token: UUID
        let task: Task<AFPBackupSnapshotManifest, any Error>
    }

    private var jobs: [AFPBackupJobConfig] = []
    private var jobsRevision: UInt64 = 0
    private let savedRevision = SavedRevision()
    private var snapshotCache: [String: [AFPBackupSnapshotManifest]] = [:]
    private var lastErrors: [String: String] = [:]
    private var activeProgress: [String: AFPBackupProgress] = [:]
    private var runningTasks: [String: RunningBackup] = [:]

    /// When the scheduler may try a job again after runs that did not finish.
    private var retries: [String: (failures: Int, notBefore: Date)] = [:]

    private var schedulerTask: Task<Void, Never>?
    private var _isSchedulerRunning: Bool = false
    private var observer: (@Sendable (AFPBackupManagerSnapshot) -> Void)?

    /// Creates a backup manager.
    ///
    /// - Parameters:
    ///   - configURL: Optional JSON file for persisting configured jobs (`nil` for ephemeral/in-memory).
    ///   - credentialsStore: Optional credential store for saved server secrets.
    ///   - pollInterval: How often the background scheduler wakes to check due jobs (default 30 seconds).
    ///   - sessionOpener: Optional custom AFP session opener. Defaults to the native transport opener on macOS/Linux.
    public init(
        configURL: URL? = nil,
        credentialsStore: (any CredentialStoring)? = nil,
        pollInterval: Duration = .seconds(30),
        sessionOpener: AFPBackupSessionOpener? = nil
    ) {
        self.configURL = configURL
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
        guard !job.name.afpTrimmedASCII().isEmpty else {
            throw AFPBackupError.invalidConfiguration("Backup target name cannot be empty.")
        }
        guard !job.transport.host.afpTrimmedASCII().isEmpty else {
            throw AFPBackupError.invalidConfiguration("Server host or AppleTalk address cannot be empty.")
        }
        guard !job.destinationPath.afpTrimmedASCII().isEmpty else {
            throw AFPBackupError.invalidConfiguration("Destination folder path cannot be empty.")
        }

        if let credentials, let store = credentialsStore {
            if let pw = credentials.password {
                try? store.set(pw, serverKey: job.credentialKey, kind: .loginPassword)
            }
            if let vpw = credentials.volumePassword {
                try? store.set(vpw, serverKey: job.credentialKey, kind: .volumePassword)
            }
        }

        if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[idx] = job
        } else {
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
    public func removeJob(id: String) async {
        cancelBackup(jobID: id)
        if let removed = jobs.first(where: { $0.id == id }),
           removed.transport.savedServerKey == nil {
            try? credentialsStore?.removeAll(serverKey: removed.credentialKey)
        }
        jobs.removeAll { $0.id == id }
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

    /// Checks every enabled scheduled job and triggers backups that are due.
    func runDueJobsIfNeeded(now: Date = Date()) async {
        let candidates = jobs.filter { $0.enabled && $0.interval.intervalSeconds != nil }
        for job in candidates {
            if Task.isCancelled { break }
            guard runningTasks[job.id] == nil else { continue }
            guard let cadence = job.interval.intervalSeconds else { continue }

            let snaps = snapshotCache[job.id] ?? []
            let lastSuccess = snaps.first(where: { $0.status.countsAsSuccess })?.completedAt
            let isDue: Bool
            if let lastSuccess {
                isDue = now.timeIntervalSince(lastSuccess) >= cadence
            } else {
                // Never backed up yet -> due immediately when scheduler runs.
                isDue = true
            }

            if let retry = retries[job.id], now < retry.notBefore { continue }

            if isDue {
                do {
                    let manifest = try await runBackupNow(jobID: job.id)
                    if manifest.status.countsAsSuccess {
                        retries.removeValue(forKey: job.id)
                    } else {
                        delayRetry(jobID: job.id, cadence: cadence, now: now)
                    }
                } catch is CancellationError {
                    // Cancelled by the user, who does not want it back a minute later. When the scheduler itself
                    // stops, the job stays due.
                    if !Task.isCancelled {
                        retries[job.id] = (failures: 0, notBefore: now.addingTimeInterval(cadence))
                    }
                } catch {
                    delayRetry(jobID: job.id, cadence: cadence, now: now)
                    logger.warning("Scheduled backup failed for '\(job.name)': \(error.localizedDescription)")
                }
            }
        }
    }

    /// Waits longer after each failed run, up to an hour, so a Mac that is switched off is not
    /// called at every poll.
    private func delayRetry(jobID: String, cadence: Double, now: Date) {
        let failures = (retries[jobID]?.failures ?? 0) + 1
        let delay = min(60 * pow(2, Double(min(failures - 1, 6))), 3_600, cadence)
        retries[jobID] = (failures, now.addingTimeInterval(delay))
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
            defer {
                Task { await session.disconnect() }
            }

            return try await AFPBackupEngine.runBackup(
                session: session,
                config: job,
                volumePassword: resolvedCreds.volumePassword,
                dryRun: dryRun,
                progress: reportProgress
            )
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
            if !dryRun {
                let updated = await AFPBackupEngine.listSnapshots(in: job.destinationPath, jobID: job.id)
                if jobs.contains(where: { $0.id == jobID }) {
                    snapshotCache[jobID] = updated
                }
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
        defer {
            Task { await session.disconnect() }
        }
        return try await AFPBackupEngine.runBackup(
            session: session,
            config: config,
            volumePassword: resolvedCreds.volumePassword,
            dryRun: dryRun,
            progress: progress
        )
    }

    /// Cancels an active backup run for `jobID`, if one is running.
    public func cancelBackup(jobID: String) {
        guard let running = runningTasks.removeValue(forKey: jobID) else { return }
        running.task.cancel()
        activeProgress.removeValue(forKey: jobID)
        notifyObserver()
    }

    // MARK: - Helpers

    private func recordProgress(_ prog: AFPBackupProgress, runToken: UUID) {
        guard runningTasks[prog.jobID]?.token == runToken else { return }
        activeProgress[prog.jobID] = prog
        notifyObserver()
    }

    private func notifyObserver() {
        guard let observer else { return }
        observer(snapshot())
    }

    private func resolveCredentials(
        for job: AFPBackupJobConfig,
        override: AFPBackupCredentials?
    ) -> AFPBackupCredentials {
        var loginPW = override?.password
        var volPW = override?.volumePassword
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

    /// Remembers which version of the job list is on disk. Only used on `AFPBackupDiskIO`'s serial queue.
    private final class SavedRevision: @unchecked Sendable {
        var number: UInt64 = 0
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
            guard revision > saved.number else { return }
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
            saved.number = revision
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
        let tx = job.transport
        let lowerTx = tx.transportType.lowercased()
        let factory = try makeServiceFactory(mode: .standalone)

        let networkTransport: NetworkTransport
        let serverAddress: AppleTalkAddress?

        if lowerTx == "tcp" || lowerTx.isEmpty {
            networkTransport = .tcp(host: tx.host, port: tx.port)
            serverAddress = nil
        } else {
            guard let addr = try? AddressParser.parseAddress(tx.host) else {
                throw AFPBackupError.invalidConfiguration(
                    "Invalid AppleTalk address '\(tx.host)'. Expected net.node.socket (e.g. 65280.226.250)."
                )
            }
            serverAddress = addr
            networkTransport = try AppleTalkDatagramOpener.resolveTransport(
                interface: tx.interface,
                transport: lowerTx
            )
        }

        let afpTransport = factory.createTransport(
            transport: networkTransport,
            serverAddress: serverAddress,
            localNode: tx.localNode
        )

        let sessionConfig = AFPSessionConfig(
            transport: networkTransport,
            username: job.isGuest ? nil : job.username,
            password: job.isGuest ? nil : credentials.password,
            initialVolume: nil,
            readOnly: true
        )
        let session = AFPSession(config: sessionConfig, transport: afpTransport)
        try await session.connect()

        do {
            try await logIn(to: session, job: job, credentials: credentials)
        } catch {
            // Nobody else can close it: the caller never gets this session.
            await session.disconnect()
            throw error
        }

        return session
        #endif
    }

    #if !os(WASI)
    private static func logIn(
        to session: AFPSession,
        job: AFPBackupJobConfig,
        credentials: AFPBackupCredentials
    ) async throws {
        if let rawUAM = job.transport.uam?.afpTrimmedASCII(), !rawUAM.isEmpty,
           let parsedMethod = AFPBackupManager.parseLoginMethod(rawUAM) {
            if parsedMethod == .guest {
                try await session.loginGuest()
            } else {
                let userBytes = Array(MacRomanCodec.encode(job.username) ?? Data(job.username.utf8))
                let passStr = credentials.password ?? ""
                let passBytes = Array(MacRomanCodec.encode(passStr) ?? Data(passStr.utf8))
                try await session.login(method: parsedMethod, user: userBytes, password: passBytes)
            }
        } else if job.isGuest || job.username.afpTrimmedASCII().isEmpty {
            try await session.loginGuest()
        } else {
            try await session.login(username: job.username, password: credentials.password ?? "")
        }
    }
    #endif

    private static func parseLoginMethod(_ raw: String) -> AFPLoginMethod? {
        switch raw.lowercased() {
        case "guest", "no user authent", "nouserauthent":
            return .guest
        case "cleartext", "cleartxt", "cleartxt passwrd", "cleartext password":
            return .cleartext
        case "randnum", "randnum exchange":
            return .randnum
        case "2way", "2-way", "twoway", "2-way randnum", "2-way randnum exchange":
            return .twoWayRandnum
        case "dhcast128", "dhx":
            return .dhcast128
        case "dhx2":
            return .dhx2
        default:
            return nil
        }
    }
}
