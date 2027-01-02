// AFPBackupModels.swift
// AfterTalkClient
//
// Shared value types, schedule definitions, snapshot manifest schema, and
// overdue-health evaluation for scheduled incremental AFP pull-backups.
//
// Pure Sendable / Codable models with zero UI or CLI dependencies so
// AfterTalkCLI, AfterTalkGUI, and AfterTalkMCP share a single implementation.

public import Foundation
#if !os(WASI)
import Crypto
#endif
import Utilities

// MARK: - Schedule Interval

/// Supported automatic backup cadence for a vintage Mac AFP backup target.
public enum AFPBackupScheduleInterval: String, Codable, CaseIterable, Sendable, Equatable {
    case manual = "manual"
    case hourly = "hourly"
    case daily = "daily"
    case weekly = "weekly"

    /// Human-readable label for GUI menus and status lines.
    public var displayName: String {
        switch self {
        case .manual: return "Manual Only"
        case .hourly: return "Hourly"
        case .daily: return "Daily"
        case .weekly: return "Weekly"
        }
    }

    /// Seconds between scheduled runs, or `nil` for `.manual`.
    public var intervalSeconds: Double? {
        switch self {
        case .manual: return nil
        case .hourly: return 3_600
        case .daily: return 86_400
        case .weekly: return 604_800
        }
    }

    /// Default overdue threshold in seconds if a target hasn't completed a backup.
    ///
    /// Adds a practical grace window over the nominal cadence (2 hours for hourly,
    /// 36 hours for daily, 9 days for weekly) so a vintage Mac that was briefly
    /// powered off doesn't trigger false alarms while genuinely missed backups do.
    public var defaultOverdueWindowSeconds: Double? {
        switch self {
        case .manual: return nil
        case .hourly: return 7_200        // 2 hours
        case .daily: return 129_600       // 36 hours
        case .weekly: return 777_600      // 9 days
        }
    }

    /// Parse a user-supplied CLI/MCP schedule string (case-insensitive).
    public static func parse(_ raw: String) -> AFPBackupScheduleInterval? {
        let trimmed = raw.trimmingASCIIWhitespace().lowercased()
        switch trimmed {
        case "manual", "none", "off": return .manual
        case "hourly", "hour", "1h": return .hourly
        case "daily", "day", "24h", "1d": return .daily
        case "weekly", "week", "7d", "1w": return .weekly
        default: return nil
        }
    }
}

// MARK: - Transport & Job Configuration

/// Transport parameters required to connect to a vintage Mac AFP server for backup.
public struct AFPBackupTransportConfig: Codable, Equatable, Sendable {
    /// Transport protocol name: `"tcp"`, `"ethertalk"`, `"ltoudp"`, `"tashtalk"`, or `"aurp"`.
    public var transportType: String
    /// Hostname/IP (for TCP/DSI) or AppleTalk `net.node.socket` (for AppleTalk transports).
    public var host: String
    /// TCP port (default 548). Ignored for AppleTalk transports.
    public var port: UInt16
    /// Interface/device/spec string (`"en0"`, `"ltoudp://239.192.76.84:1954"`, `"/dev/cu.usbserial-..."`, `"aurp://host:387"`).
    public var interface: String?
    /// Optional local AppleTalk node hint.
    public var localNode: UInt8?
    /// Optional explicit UAM string. `"cleartext"` permits sending the password unencrypted; without
    /// it, a server that accepts only that fails with an error (`"guest"`, `"cleartext"`, `"randnum"`, `"2way"`, `"dhcast128"`, `"dhx2"`).
    public var uam: String?
    /// Optional `SavedServer.key` linking this backup job to existing Keychain credentials.
    public var savedServerKey: String?
    /// The name of a saved AppleTalk server. Another Mac can have its address by now, so the login goes only to a
    /// server that says this name.
    public var serverName: String?
    /// The AppleTalk zone of ``serverName``, or `nil` when it is not known.
    public var serverZone: String?

    public init(
        transportType: String = "tcp",
        host: String,
        port: UInt16 = 548,
        interface: String? = nil,
        localNode: UInt8? = nil,
        uam: String? = nil,
        savedServerKey: String? = nil,
        serverName: String? = nil,
        serverZone: String? = nil
    ) {
        self.transportType = transportType
        self.host = host
        self.port = port
        self.interface = interface
        self.localNode = localNode
        self.uam = uam
        self.savedServerKey = savedServerKey
        self.serverName = serverName
        self.serverZone = serverZone
    }

    /// Compact human-readable endpoint description.
    public var endpointDescription: String {
        switch transportType.lowercased() {
        case "tcp":
            return port == 548 ? host : "\(host):\(port)"
        case "ethertalk":
            if let iface = interface, !iface.isEmpty {
                return "AT \(host) (\(iface))"
            }
            return "AT \(host)"
        case "ltoudp":
            return "LToUDP \(host)"
        case "tashtalk":
            return "TashTalk \(host)"
        case "aurp":
            return "AURP \(host)"
        default:
            return host
        }
    }
}

/// Persistent configuration for one vintage Mac incremental AFP pull-backup target.
///
/// Passwords are never encoded into JSON. Login and volume passwords are stored
/// in `CredentialStoring` (Keychain on macOS) or supplied transiently at runtime.
public struct AFPBackupJobConfig: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var transport: AFPBackupTransportConfig
    public var isGuest: Bool
    public var username: String
    /// AFP volume name to back up (if empty, backs up the first available volume on the server).
    public var volumeName: String
    /// Remote directory path inside the volume (default `"/"` for the entire volume).
    public var remoteSubpath: String
    /// Local host directory where timestamped snapshots and `manifest.json` files are written.
    public var destinationPath: String
    /// Automatic backup cadence.
    public var interval: AFPBackupScheduleInterval
    /// Whether this target participates in automatic scheduled runs.
    public var enabled: Bool
    /// Optional maximum number of completed snapshots to retain (`nil` keeps all snapshots).
    public var maxSnapshotsToKeep: Int?
    /// Optional custom overdue warning threshold in seconds (overrides `interval.defaultOverdueWindowSeconds`).
    public var overdueAfterSeconds: Double?
    /// Whether to include Classic Mac hidden root folders (`Trash`, `Desktop Folder`, `Temporary Items`, etc.).
    public var includeSystemFolders: Bool
    /// When this backup target was created.
    public var createdAt: Date
    /// When the server, volume or folder of this target was last changed, for the overdue warning.
    /// ``AFPBackupManager/upsertJob(_:credentials:)`` sets it.
    public var sourceChangedAt: Date?
    /// The ``destinationPath`` of the last successful run. ``AFPBackupManager`` sets it. When that folder is missing
    /// later, its disk is probably not connected.
    public var lastUsedDestination: String?

    /// The folder of the server that this target backs up.
    var source: AFPBackupSource {
        AFPBackupSource(
            transport: transport.transportType.lowercased(), host: transport.host.lowercased(), port: transport.port,
            volume: volumeName, folder: AFPBackupEngine.normalizeRemoteSubpath(remoteSubpath))
    }

    /// How far a backup can be in the future, in seconds: clocks are corrected by a little all the time.
    static let clockTolerance = 300.0

    /// When the current source was last backed up. `snapshots` are the ones of this job, which can hold an earlier
    /// source: they belong to the job ID, which an edit keeps. One that does not say what it holds counts only while
    /// the source never changed. One from the future was made while the clock was wrong, so its age is not known.
    func lastSuccess(in snapshots: [AFPBackupSnapshotManifest], now: Date) -> Date? {
        snapshots
            .filter { $0.completedAt <= now.addingTimeInterval(Self.clockTolerance) && $0.status.countsAsSuccess && ($0.source.map { $0 == source } ?? (sourceChangedAt == nil)) }
            .map(\.completedAt)
            .max()
    }

    /// Keychain account prefix used when this job is not linked to a `SavedServer`.
    public var credentialKey: String {
        if let saved = transport.savedServerKey, !saved.isEmpty {
            return saved
        }
        return "backup://\(id)"
    }

    /// Effective overdue window in seconds, or `nil` when overdue tracking is inactive.
    public var effectiveOverdueWindowSeconds: Double? {
        if let custom = overdueAfterSeconds, custom > 0 {
            return custom
        }
        return interval.defaultOverdueWindowSeconds
    }

    public init(
        id: String = UUID().uuidString,
        name: String,
        transport: AFPBackupTransportConfig,
        isGuest: Bool = true,
        username: String = "",
        volumeName: String = "",
        remoteSubpath: String = "/",
        destinationPath: String,
        interval: AFPBackupScheduleInterval = .daily,
        enabled: Bool = true,
        maxSnapshotsToKeep: Int? = nil,
        overdueAfterSeconds: Double? = nil,
        includeSystemFolders: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.isGuest = isGuest
        self.username = username
        self.volumeName = volumeName
        self.remoteSubpath = remoteSubpath
        self.destinationPath = destinationPath
        self.interval = interval
        self.enabled = enabled
        self.maxSnapshotsToKeep = maxSnapshotsToKeep
        self.overdueAfterSeconds = overdueAfterSeconds
        self.includeSystemFolders = includeSystemFolders
        self.createdAt = createdAt
    }

    /// An ID that is the same for every run with the same source and destination.
    ///
    /// One-shot runs and jobs without a configured ID use it, so a later run recognizes the
    /// snapshots of an earlier one. Users may see different files, so each has its own.
    ///
    /// - Parameter username: Empty for guests.
    public static func stableID(
        transport: AFPBackupTransportConfig,
        username: String,
        volumeName: String,
        remoteSubpath: String,
        destinationPath: String
    ) -> String {
        "auto-" + hash(of: [
            transport.transportType.lowercased(), transport.host.lowercased(), String(transport.port),
            transport.interface ?? "", username, volumeName, remoteSubpath, destinationPath,
        ])
    }

    /// A short name for a list of texts that is the same each time.
    static func hash(of parts: [String]) -> String {
        let source = parts.joined(separator: "\u{0}")
        #if os(WASI)
        // No crypto library there. The ID only has to be the same each time.
        return Data(source.utf8).afpLowercaseHexString()
        #else
        return Data(SHA256.hash(data: Data(source.utf8)).prefix(16)).afpLowercaseHexString()
        #endif
    }
}

/// Ephemeral runtime credentials passed for a backup run (never persisted to JSON).
public struct AFPBackupCredentials: Sendable, Equatable {
    public var password: String?
    public var volumePassword: String?

    public init(password: String? = nil, volumePassword: String? = nil) {
        self.password = password
        self.volumePassword = volumePassword
    }
}

// MARK: - Snapshot Manifest Schema

/// Action taken for an individual file during a backup snapshot run.
public enum AFPBackupEntryAction: String, Codable, Equatable, Sendable {
    /// File was new or modified and streamed from the vintage Mac.
    case copied
    /// File was unchanged from the previous snapshot and hard-linked (or carried forward).
    case linked
    /// Dry-run mode detected the file would be copied.
    case wouldCopy
    /// File encountered an error and could not be backed up.
    case error
}

/// Per-file metadata record stored inside a snapshot's `manifest.json`.
///
/// Captures the exact AFP attributes needed for fast incremental change detection:
/// whole-second AFP modification timestamp, data/resource fork lengths, and the
/// 32-byte FinderInfo digest (hex-encoded).
public struct AFPBackupFileRecord: Codable, Equatable, Sendable {
    /// Sanitized local relative path under the snapshot's volume root (e.g. `"Documents/Letter"`).
    public var relativePath: String
    /// Original AFP relative path components joined by `"/"`.
    public var remotePath: String
    /// Data fork byte length.
    public var dataForkLength: Int64
    /// Resource fork byte length.
    public var resourceForkLength: Int64
    /// AFP modification timestamp rounded to whole seconds since 1970-01-01 on the server's own clock. It does not
    /// move when that clock is set or the time zone changes, so an unchanged file stays recognizable.
    /// Per *Inside AppleTalk, 2nd Ed.* Ch. 13, AFP timestamps have 1-second resolution.
    public var modificationTimestamp: Int64?
    /// AFP creation timestamp rounded to whole seconds since 1970-01-01 UTC.
    public var creationTimestamp: Int64?
    /// 64-character lowercase hex encoding of the 32-byte FinderInfo, if present.
    public var finderInfoHex: String?
    /// 4-character HFS Type code (e.g. `"TEXT"`, `"APPL"`), if printable.
    public var fileType: String?
    /// 4-character HFS Creator code (e.g. `"ttxt"`, `"MACS"`), if printable.
    public var fileCreator: String?
    /// Action taken for this file during this snapshot.
    public var action: AFPBackupEntryAction
    /// Bytes transferred over the network for this entry (`0` when linked/unchanged).
    public var bytesTransferred: Int64

    public init(
        relativePath: String,
        remotePath: String,
        dataForkLength: Int64,
        resourceForkLength: Int64,
        modificationTimestamp: Int64?,
        creationTimestamp: Int64?,
        finderInfoHex: String?,
        fileType: String?,
        fileCreator: String?,
        action: AFPBackupEntryAction,
        bytesTransferred: Int64
    ) {
        self.relativePath = relativePath
        self.remotePath = remotePath
        self.dataForkLength = dataForkLength
        self.resourceForkLength = resourceForkLength
        self.modificationTimestamp = modificationTimestamp
        self.creationTimestamp = creationTimestamp
        self.finderInfoHex = finderInfoHex
        self.fileType = fileType
        self.fileCreator = fileCreator
        self.action = action
        self.bytesTransferred = bytesTransferred
    }

    /// Total logical bytes (data fork + resource fork).
    public var totalForkBytes: Int64 {
        dataForkLength.saturatingAdd(resourceForkLength)
    }

    /// Returns `true` when this manifest record matches the newly scanned AFP metadata,
    /// meaning the file has not changed since the previous snapshot.
    public func matchesRemote(
        dataForkLength: Int64,
        resourceForkLength: Int64,
        modificationTimestamp: Int64?,
        finderInfoHex: String?
    ) -> Bool {
        guard self.action == .copied || self.action == .linked else {
            return false
        }
        guard self.dataForkLength == dataForkLength,
              self.resourceForkLength == resourceForkLength else {
            return false
        }
        // Require modification date equality when either side has a timestamp.
        // If both sides lack a modification timestamp (rare on synthetic servers),
        // fall through to FinderInfo check; if only one has a timestamp, treat as changed.
        if self.modificationTimestamp != modificationTimestamp {
            return false
        }
        if self.finderInfoHex != finderInfoHex {
            return false
        }
        return true
    }
}

/// A single per-file or per-directory error captured during a snapshot run.
public struct AFPBackupFileError: Codable, Equatable, Sendable {
    public var relativePath: String
    public var message: String

    public init(relativePath: String, message: String) {
        self.relativePath = relativePath
        self.message = message
    }
}

/// Overall completion state of a backup snapshot.
public enum AFPBackupSnapshotStatus: String, Codable, Equatable, Sendable {
    case completed
    case completedWithErrors
    case cancelled
    case failed
    case dryRun

    /// True if this snapshot is complete enough to serve as the incremental baseline for the next run.
    public var isUsableAsBaseline: Bool {
        self == .completed || self == .completedWithErrors
    }

    /// True if this snapshot counts as a successful backup for overdue health calculations.
    public var countsAsSuccess: Bool {
        self == .completed || self == .completedWithErrors
    }

    public var displayName: String {
        switch self {
        case .completed: return "Completed"
        case .completedWithErrors: return "Completed (with errors)"
        case .cancelled: return "Cancelled"
        case .failed: return "Failed"
        case .dryRun: return "Dry Run"
        }
    }
}

/// The folder of a server that a backup target points at.
public struct AFPBackupSource: Codable, Equatable, Sendable {
    var transport: String
    var host: String
    var port: UInt16
    var volume: String
    var folder: String
}

/// JSON manifest persisted at `<snapshotDir>/manifest.json` for every backup snapshot.
public struct AFPBackupSnapshotManifest: Codable, Identifiable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let manifestFilename = "manifest.json"
    public static let latestPointerFilename = ".latest-snapshot"

    public var schemaVersion: Int
    /// Snapshot identifier & directory name (e.g. `"2026-12-28_223508"`).
    public var id: String
    public var jobID: String
    public var jobName: String
    public var serverName: String
    public var volumeName: String
    public var remoteSubpath: String
    /// Subdirectory inside the snapshot containing backed-up volume files (e.g. `"Macintosh HD"`).
    public var contentSubdirectory: String
    /// Full local path to the snapshot directory.
    public var snapshotPath: String
    /// ID of the previous snapshot used for incremental comparison & hard-linking, if any.
    public var previousSnapshotID: String?
    public var startedAt: Date
    public var completedAt: Date
    public var durationSeconds: Double
    public var status: AFPBackupSnapshotStatus
    public var filesCopied: Int
    public var filesSkipped: Int
    public var directoriesCreated: Int
    public var bytesTransferred: Int64
    public var totalLogicalBytes: Int64
    public var errors: [AFPBackupFileError]
    public var entries: [AFPBackupFileRecord]
    /// What the target pointed at when this snapshot was made.
    public var source: AFPBackupSource?

    public init(
        schemaVersion: Int = AFPBackupSnapshotManifest.currentSchemaVersion,
        id: String,
        jobID: String,
        jobName: String,
        serverName: String,
        volumeName: String,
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
        entries: [AFPBackupFileRecord],
        source: AFPBackupSource? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.jobID = jobID
        self.jobName = jobName
        self.serverName = serverName
        self.volumeName = volumeName
        self.remoteSubpath = remoteSubpath
        self.contentSubdirectory = contentSubdirectory
        self.snapshotPath = snapshotPath
        self.previousSnapshotID = previousSnapshotID
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.durationSeconds = durationSeconds
        self.status = status
        self.filesCopied = filesCopied
        self.filesSkipped = filesSkipped
        self.directoriesCreated = directoriesCreated
        self.bytesTransferred = bytesTransferred
        self.totalLogicalBytes = totalLogicalBytes
        self.errors = errors
        self.entries = entries
        self.source = source
    }

    /// Total files examined (copied + skipped + errors).
    public var totalFiles: Int {
        filesCopied + filesSkipped + errors.count
    }

    /// Returns a lightweight copy without the per-file `entries` array for compact RPC/UI lists.
    public func withoutEntries() -> AFPBackupSnapshotManifest {
        var copy = self
        copy.entries = []
        return copy
    }

    /// A manifest read from disk without its file records, which are skipped and never take up memory.
    struct Summary: Decodable {
        let manifest: AFPBackupSnapshotManifest

        private enum CodingKeys: String, CodingKey {
            case schemaVersion, id, jobID, jobName, serverName, volumeName, remoteSubpath, contentSubdirectory
            case snapshotPath, previousSnapshotID, startedAt, completedAt, durationSeconds, status, filesCopied
            case filesSkipped, directoriesCreated, bytesTransferred, totalLogicalBytes, errors, source
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            manifest = AFPBackupSnapshotManifest(
                schemaVersion: try values.decode(Int.self, forKey: .schemaVersion),
                id: try values.decode(String.self, forKey: .id),
                jobID: try values.decode(String.self, forKey: .jobID),
                jobName: try values.decode(String.self, forKey: .jobName),
                serverName: try values.decode(String.self, forKey: .serverName),
                volumeName: try values.decode(String.self, forKey: .volumeName),
                remoteSubpath: try values.decode(String.self, forKey: .remoteSubpath),
                contentSubdirectory: try values.decode(String.self, forKey: .contentSubdirectory),
                snapshotPath: try values.decode(String.self, forKey: .snapshotPath),
                previousSnapshotID: try values.decodeIfPresent(String.self, forKey: .previousSnapshotID),
                startedAt: try values.decode(Date.self, forKey: .startedAt),
                completedAt: try values.decode(Date.self, forKey: .completedAt),
                durationSeconds: try values.decode(Double.self, forKey: .durationSeconds),
                status: try values.decode(AFPBackupSnapshotStatus.self, forKey: .status),
                filesCopied: try values.decode(Int.self, forKey: .filesCopied),
                filesSkipped: try values.decode(Int.self, forKey: .filesSkipped),
                directoriesCreated: try values.decode(Int.self, forKey: .directoriesCreated),
                bytesTransferred: try values.decode(Int64.self, forKey: .bytesTransferred),
                totalLogicalBytes: try values.decode(Int64.self, forKey: .totalLogicalBytes),
                errors: try values.decode([AFPBackupFileError].self, forKey: .errors),
                entries: [],
                source: try values.decodeIfPresent(AFPBackupSource.self, forKey: .source)
            )
        }
    }
}

// MARK: - Live Progress & Health Status

/// Current phase of an in-flight backup run.
public enum AFPBackupPhase: String, Codable, Equatable, Sendable {
    case connecting
    case scanning
    case backingUp
    case finalizing

    public var displayName: String {
        switch self {
        case .connecting: return "Connecting…"
        case .scanning: return "Scanning volume…"
        case .backingUp: return "Backing up files…"
        case .finalizing: return "Finalizing snapshot…"
        }
    }
}

/// Live progress event emitted during a backup run.
public struct AFPBackupProgress: Codable, Equatable, Sendable {
    public var jobID: String
    public var jobName: String
    public var phase: AFPBackupPhase
    public var filesScanned: Int
    public var filesProcessed: Int
    public var totalFiles: Int
    public var filesCopied: Int
    public var filesSkipped: Int
    public var bytesTransferred: Int64
    public var totalBytesToTransfer: Int64
    public var currentFile: String

    public init(
        jobID: String,
        jobName: String,
        phase: AFPBackupPhase,
        filesScanned: Int = 0,
        filesProcessed: Int = 0,
        totalFiles: Int = 0,
        filesCopied: Int = 0,
        filesSkipped: Int = 0,
        bytesTransferred: Int64 = 0,
        totalBytesToTransfer: Int64 = 0,
        currentFile: String = ""
    ) {
        self.jobID = jobID
        self.jobName = jobName
        self.phase = phase
        self.filesScanned = filesScanned
        self.filesProcessed = filesProcessed
        self.totalFiles = totalFiles
        self.filesCopied = filesCopied
        self.filesSkipped = filesSkipped
        self.bytesTransferred = bytesTransferred
        self.totalBytesToTransfer = totalBytesToTransfer
        self.currentFile = currentFile
    }

    /// Progress fraction in `0.0 ... 1.0`.
    public var fraction: Double {
        if totalBytesToTransfer > 0 {
            return min(1.0, max(0.0, Double(bytesTransferred) / Double(totalBytesToTransfer)))
        }
        if totalFiles > 0 {
            return min(1.0, max(0.0, Double(filesProcessed) / Double(totalFiles)))
        }
        return 0.0
    }
}

/// Overall health state for a configured backup target.
public enum AFPBackupHealthStatus: String, Codable, Equatable, Sendable {
    case healthy
    case overdue
    case failing
    case neverBackedUp
    case running
    case disabled

    public var displayName: String {
        switch self {
        case .healthy: return "Up to Date"
        case .overdue: return "Overdue"
        case .failing: return "Last Run Failed"
        case .neverBackedUp: return "Never Backed Up"
        case .running: return "Backing Up…"
        case .disabled: return "Disabled"
        }
    }
}

/// Evaluated status snapshot for a single configured backup target.
public struct AFPBackupJobStatus: Codable, Identifiable, Equatable, Sendable {
    public var id: String { job.id }
    public var job: AFPBackupJobConfig
    public var health: AFPBackupHealthStatus
    public var isRunning: Bool
    public var lastSnapshot: AFPBackupSnapshotManifest?
    public var lastSuccessfulAt: Date?
    public var nextScheduledAt: Date?
    public var overdueBySeconds: Double?
    public var overdueWarning: String?
    public var lastError: String?
    public var snapshotCount: Int
    public var activeProgress: AFPBackupProgress?

    public init(
        job: AFPBackupJobConfig,
        health: AFPBackupHealthStatus,
        isRunning: Bool,
        lastSnapshot: AFPBackupSnapshotManifest?,
        lastSuccessfulAt: Date?,
        nextScheduledAt: Date?,
        overdueBySeconds: Double?,
        overdueWarning: String?,
        lastError: String?,
        snapshotCount: Int,
        activeProgress: AFPBackupProgress?
    ) {
        self.job = job
        self.health = health
        self.isRunning = isRunning
        self.lastSnapshot = lastSnapshot
        self.lastSuccessfulAt = lastSuccessfulAt
        self.nextScheduledAt = nextScheduledAt
        self.overdueBySeconds = overdueBySeconds
        self.overdueWarning = overdueWarning
        self.lastError = lastError
        self.snapshotCount = snapshotCount
        self.activeProgress = activeProgress
    }
}

/// Aggregate snapshot of the entire backup manager state.
public struct AFPBackupManagerSnapshot: Codable, Equatable, Sendable {
    public var isSchedulerRunning: Bool
    public var jobs: [AFPBackupJobStatus]
    public var overdueCount: Int
    public var runningCount: Int
    public var updatedAt: Date

    public init(
        isSchedulerRunning: Bool,
        jobs: [AFPBackupJobStatus],
        overdueCount: Int,
        runningCount: Int,
        updatedAt: Date = Date()
    ) {
        self.isSchedulerRunning = isSchedulerRunning
        self.jobs = jobs
        self.overdueCount = overdueCount
        self.runningCount = runningCount
        self.updatedAt = updatedAt
    }
}

// MARK: - Overdue & Health Evaluator

/// Pure deterministic health & overdue evaluator for vintage Mac backup targets.
public enum AFPBackupHealthEvaluator {
    /// Evaluate the health, next scheduled run, and overdue warning for a backup job.
    public static func evaluate(
        job: AFPBackupJobConfig,
        snapshots: [AFPBackupSnapshotManifest],
        isRunning: Bool,
        activeProgress: AFPBackupProgress?,
        lastError: String?,
        now: Date = Date()
    ) -> AFPBackupJobStatus {
        let sorted = snapshots.sorted { $0.completedAt > $1.completedAt }
        let lastSnapshot = sorted.first?.withoutEntries()
        let lastSuccessfulAt = job.lastSuccess(in: snapshots, now: now)
        // A target whose source changed is due from that moment on, as a new one is from its creation.
        let waitingSince = max(job.createdAt, job.sourceChangedAt ?? .distantPast)

        let nextScheduledAt: Date? = {
            guard job.enabled, let interval = job.interval.intervalSeconds else { return nil }
            let reference = lastSuccessfulAt ?? waitingSince
            let next = reference.addingTimeInterval(interval)
            return next < now ? now : next
        }()

        // Compute overdue duration when automatic scheduling is enabled.
        var overdueBy: Double? = nil
        var overdueWarning: String? = nil
        if job.enabled, let overdueWindow = job.effectiveOverdueWindowSeconds {
            let reference = lastSuccessfulAt ?? waitingSince
            let elapsed = now.timeIntervalSince(reference)
            if elapsed > overdueWindow {
                let over = elapsed - overdueWindow
                overdueBy = over
                if let lastSuccessfulAt {
                    let ageStr = formatElapsedBrief(now.timeIntervalSince(lastSuccessfulAt))
                    overdueWarning = "No completed backup in \(ageStr) (expected \(job.interval.displayName.lowercased()))."
                } else {
                    let ageStr = formatElapsedBrief(elapsed)
                    overdueWarning = "Has never completed a backup (configured \(ageStr) ago)."
                }
            }
        }

        let health: AFPBackupHealthStatus
        if isRunning {
            health = .running
        } else if !job.enabled {
            health = .disabled
        } else if overdueWarning != nil {
            health = .overdue
        } else if let err = lastError, !err.isEmpty {
            health = .failing
        } else if let snap = lastSnapshot, snap.status == .failed {
            health = .failing
        } else if lastSuccessfulAt == nil {
            health = .neverBackedUp
        } else {
            health = .healthy
        }

        return AFPBackupJobStatus(
            job: job,
            health: health,
            isRunning: isRunning,
            lastSnapshot: lastSnapshot,
            lastSuccessfulAt: lastSuccessfulAt,
            nextScheduledAt: nextScheduledAt,
            overdueBySeconds: overdueBy,
            overdueWarning: overdueWarning,
            lastError: lastError,
            snapshotCount: sorted.count,
            activeProgress: activeProgress
        )
    }

    /// Whether the backups in a folder are up to date, when no job is known: judged by the source that was backed up
    /// last.
    ///
    /// - Parameters:
    ///   - snapshots: All snapshots in the folder.
    ///   - host: Together with `port`, `volume` and `folder`: only backups of this server, port, volume and folder
    ///     count. `nil` for any.
    public static func evaluateFolder(
        name: String,
        destinationPath: String,
        snapshots: [AFPBackupSnapshotManifest],
        host: String? = nil,
        port: UInt16? = nil,
        volume: String? = nil,
        folder: String? = nil,
        interval: AFPBackupScheduleInterval,
        overdueAfterSeconds: Double?,
        now: Date = Date()
    ) -> AFPBackupJobStatus {
        let folder = folder.map(AFPBackupEngine.normalizeRemoteSubpath)
        let wanted = snapshots.filter { snapshot in
            if let host, snapshot.source?.host != host.lowercased() { return false }
            if let port, snapshot.source?.port != port { return false }
            if let volume, snapshot.volumeName != volume { return false }
            if let folder, AFPBackupEngine.normalizeRemoteSubpath(snapshot.remoteSubpath) != folder { return false }
            return true
        }
        let latest = now.addingTimeInterval(AFPBackupJobConfig.clockTolerance)
        let newest = wanted.filter { $0.status.countsAsSuccess && $0.completedAt <= latest }.max { $0.completedAt < $1.completedAt }
            ?? wanted.max { $0.completedAt < $1.completedAt }
        let job = AFPBackupJobConfig(
            name: name,
            transport: AFPBackupTransportConfig(
                transportType: newest?.source?.transport ?? "tcp", host: newest?.source?.host ?? host ?? "",
                port: newest?.source?.port ?? port ?? 548
            ),
            volumeName: newest?.source?.volume ?? volume ?? "",
            remoteSubpath: newest?.source?.folder ?? folder ?? "/",
            destinationPath: destinationPath,
            interval: interval,
            overdueAfterSeconds: overdueAfterSeconds,
            createdAt: now
        )
        return evaluate(
            job: job, snapshots: wanted.filter { $0.source == newest?.source }, isRunning: false, activeProgress: nil,
            lastError: nil, now: now
        )
    }

    /// Formats an elapsed duration in concise human terms (e.g. `"3h 15m"`, `"2d 4h"`).
    public static func formatElapsedBrief(_ seconds: Double) -> String {
        let clamped = max(0, Int64(seconds.rounded()))
        if clamped < 60 { return "\(clamped)s" }
        let minutes = clamped / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let remMin = minutes % 60
        if hours < 24 {
            return remMin > 0 ? "\(hours)h \(remMin)m" : "\(hours)h"
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? "\(days)d \(remHours)h" : "\(days)d"
    }
}

// MARK: - Backup Errors

/// Why a backup could not be made.
public enum AFPBackupError: Error, LocalizedError, Sendable {
    case invalidConfiguration(String)
    case jobNotFound(String)
    case jobAlreadyRunning(String)
    case jobNotRunning(String)
    /// The change applies until the app quits, but the job list could not be written.
    case jobsNotSaved(String)
    case volumeNotFound(String)
    case destinationUnavailable(String)
    case connectionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let msg): return "Invalid backup configuration: \(msg)"
        case .jobNotFound(let id): return "Backup job not found: \(id)"
        case .jobAlreadyRunning(let name): return "A backup for '\(name)' is already running."
        case .jobNotRunning(let name): return "No backup for '\(name)' is running."
        case .jobsNotSaved(let msg): return "The list of backups could not be saved: \(msg)"
        case .volumeNotFound(let name): return "AFP volume '\(name)' was not found on the server."
        case .destinationUnavailable(let msg): return "Backup destination unavailable: \(msg)"
        case .connectionFailed(let msg): return "Could not connect to AFP server: \(msg)"
        }
    }
}

// MARK: - Pure Swift WASI-Safe Helpers

extension String {
}

extension Data {
    /// Lowercase hexadecimal string representation (pure Swift, WASI-safe).
    func afpLowercaseHexString() -> String {
        let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(count * 2)
        for byte in self {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
