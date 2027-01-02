// BackupService+MCP.swift
// AfterTalkGUI

import AfterTalkClient
import AfterTalkDaemon
import AfterTalkMCP
import MCP

extension BackupService: MCPService {
    var mcpName: String { "backup" }
    var mcpKind: String { "backup" }

    var mcpStateName: String { "backups" }
    /// The schedule starts in a task of its own.
    var isStartingForMCP: Bool { !isRunning && errorMessage.isEmpty }
    func startForMCP(in app: AppState) { startScheduler() }
    func stopForMCP(graceSeconds: Int?, message: String?) async -> Bool {
        stopScheduler()
        return true
    }

    func mcpStatus() async -> DaemonValue? {
        DaemonServiceSnapshots.encodeBackupSnapshot(await manager.snapshot(), serviceID: mcpID)
    }

    nonisolated func performMCPAction(_ call: MCPServiceCall) async throws -> MCP.Value? {
        func jobID() throws -> String {
            try call.text(call.params["job_id"] != nil ? "job_id" : call.params["id"] != nil ? "id" : "job_id")
        }
        var answer: [String: DaemonValue] = ["service_id": .string(call.serviceID)]
        switch call.action {
        case "refresh":
            await manager.refreshSnapshots()
            return try await call.status()
        // The backups in a folder, whichever job made them.
        case "list_snapshots" where call.params["job_id"] == nil && call.params["id"] == nil
            && call.params["destination"] != nil:
            let found = try await call.performStandalone()
            var fields = found.objectValue ?? [:]
            fields["service_id"] = .string(call.serviceID)
            return .object(fields)
        case "list_jobs":
            return DaemonValue.object(
                DaemonServiceSnapshots.encodeBackupJobs(await manager.snapshot(), serviceID: call.serviceID)
            ).toMCPValue()
        case "add_job":
            let parsed = try MCPServiceConfigParser.parseBackupJob(call.params)
            let saved = try await upsertJob(parsed.job, credentials: parsed.credentials)
            answer["job"] = DaemonValue.fromEncodable(saved)
            answer["ok"] = true
        case "remove_job":
            let jobID = try jobID()
            guard await removeJob(id: jobID) else { throw AFPBackupError.jobNotFound(jobID) }
            answer["job_id"] = .string(jobID)
            answer["removed"] = true
            answer["ok"] = true
        case "run_now":
            let jobID = try jobID()
            let manifest = try await manager.runBackupNow(jobID: jobID, dryRun: call.params["dry_run"]?.boolValue ?? false)
            answer["job_id"] = .string(jobID)
            answer["snapshot"] = DaemonValue.fromEncodable(manifest.withoutEntries())
            answer["ok"] = .bool(manifest.status != .failed)
        case "cancel":
            let jobID = try jobID()
            try await manager.cancelRunningBackup(jobID: jobID)
            answer["job_id"] = .string(jobID)
            answer["cancelled"] = true
            answer["ok"] = true
        case "list_snapshots":
            let jobID = try jobID()
            let snapshots = try await manager.listSnapshots(forJobID: jobID)
            answer["job_id"] = .string(jobID)
            answer["count"] = .int(snapshots.count)
            answer["snapshots"] = DaemonValue.fromEncodable(snapshots)
        default:
            return nil
        }
        return DaemonValue.object(answer).toMCPValue()
    }
}
