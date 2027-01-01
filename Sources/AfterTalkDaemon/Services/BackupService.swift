// BackupService.swift
// AfterTalkDaemon

#if !os(WASI)

import AFPSession
import AfterTalkClient
import Foundation

/// Scheduled backups of file servers.
final class BackupService: ManagedService {
    static let kind = DaemonServiceKind.backup

    let id: String
    private let manager: AFPBackupManager

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let config = start.config
        let sessionOpener = try Self.makeSessionOpener(
            useXPC: start.options.useXPC,
            receiveInterface: start.defaults.receiveInterface
        )
        start.networkUse.addReceiveInterface()
        let settingsFile = Self.settingsFile(config)
        let manager = AFPBackupManager(
            configURL: settingsFile,
            destinationNotes: settingsFile == nil ? AFPBackupManager.defaultDestinationNotes() : nil,
            sessionOpener: sessionOpener
        )
        // Read all jobs before saving the first, so a mistake in one leaves the saved jobs alone.
        let jobs = try (config["jobs"]?.arrayValue ?? []).compactMap(\.objectValue).map {
            try DaemonServiceConfigParser.parseBackupJob($0, secrets: start.secrets)
        }
        for parsed in jobs {
            _ = try await manager.upsertJob(parsed.job, credentials: parsed.credentials)
        }
        parts.add { await manager.stopScheduler() }
        if config["start_scheduler"]?.boolValue ?? true {
            await manager.startScheduler()
        } else {
            await manager.refreshSnapshots()
        }
        id = start.id
        self.manager = manager
    }

    /// Creates a backup session opener routed through the daemon's configured runtime mode
    /// (standalone direct network vs macOS XPC `AfterTalkHelper`).
    static func makeSessionOpener(
        useXPC: Bool,
        receiveInterface: String? = nil
    ) throws -> AFPBackupSessionOpener {
        let factory = try makeServiceFactory(
            mode: useXPC ? .xpc : .standalone,
            receiveInterface: receiveInterface
        )
        return AFPBackupManager.sessionOpener(factory: factory)
    }

    /// Where the jobs are saved, or nil to keep them in memory.
    private static func settingsFile(_ config: [String: DaemonValue]) -> URL? {
        if let path = config["config_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            return URL(fileURLWithPath: DaemonConfigStore.expandPath(path))
        }
        return config["use_default_config"]?.boolValue == true ? AFPBackupManager.defaultConfigURL() : nil
    }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodeBackupSnapshot(await manager.snapshot(), serviceID: id)
    }

    func perform(_ action: ServiceAction) async throws -> DaemonValue? {
        let params = action.params
        let jobID = (params["job_id"]?.stringValue ?? params["id"]?.stringValue).flatMap { $0.isEmpty ? nil : $0 }
        func requiredJobID() throws -> String {
            guard let jobID else { throw DaemonError.invalidArgument("'job_id' is required for \(action.name).") }
            return jobID
        }
        switch action.name {
        case "list_jobs":
            return .object(DaemonServiceSnapshots.encodeBackupJobs(await manager.snapshot(), serviceID: id))
        case "add_job":
            let parsed = try DaemonServiceConfigParser.parseBackupJob(params, secrets: action.secrets)
            let saved = try await manager.upsertJob(parsed.job, credentials: parsed.credentials)
            return answer(["job": DaemonValue.fromEncodable(saved), "ok": true])
        case "remove_job":
            let jobID = try requiredJobID()
            guard await manager.removeJob(id: jobID) else { throw AFPBackupError.jobNotFound(jobID) }
            return answer(["job_id": .string(jobID), "removed": true, "ok": true])
        case "run_now":
            let jobID = try requiredJobID()
            let password = try action.secrets.value(of: "password", in: params)
            let volumePassword = try action.secrets.value(of: "volume_password", in: params)
            let manifest = try await manager.runBackupNow(
                jobID: jobID,
                dryRun: params["dry_run"]?.boolValue ?? false,
                credentials: password != nil || volumePassword != nil
                    ? AFPBackupCredentials(password: password, volumePassword: volumePassword) : nil
            )
            return answer([
                "job_id": .string(jobID),
                "snapshot": DaemonValue.fromEncodable(manifest.withoutEntries()),
                "ok": .bool(manifest.status != .failed),
            ])
        case "cancel":
            let jobID = try requiredJobID()
            try await manager.cancelRunningBackup(jobID: jobID)
            return answer(["job_id": .string(jobID), "cancelled": true, "ok": true])
        case "list_snapshots":
            if let jobID {
                let snapshots = try await manager.listSnapshots(forJobID: jobID)
                return answer([
                    "job_id": .string(jobID),
                    "count": .int(snapshots.count),
                    "snapshots": DaemonValue.fromEncodable(snapshots),
                ])
            }
            guard let fields = await Self.snapshots(inDestinationOf: params) else {
                throw DaemonError.invalidArgument("'job_id' or 'destination' is required for list_snapshots.")
            }
            return answer(fields)
        case "refresh":
            await manager.refreshSnapshots()
            return await status()
        default:
            return nil
        }
    }

    static func performWithoutService(_ action: ServiceAction) async throws -> DaemonValue? {
        guard action.name == "list_snapshots" else { return nil }
        guard let fields = await snapshots(inDestinationOf: action.params) else {
            throw DaemonError.invalidArgument("'destination' is required for stateless backup list_snapshots.")
        }
        return .object(fields)
    }

    /// The backups in the folder `destination`. Nil if the parameters name none.
    private static func snapshots(inDestinationOf params: [String: DaemonValue]) async -> [String: DaemonValue]? {
        guard let path = params["destination"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return nil }
        let destination = DaemonConfigStore.expandPath(path)
        let snapshots = await AFPBackupEngine.listSnapshots(in: destination)
        return [
            "destination": .string(destination),
            "count": .int(snapshots.count),
            "snapshots": DaemonValue.fromEncodable(snapshots),
        ]
    }
}

#endif
