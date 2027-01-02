// BackupService+Demo.swift
// AfterTalkGUI
//
// Made-up backups for screenshots.

import Foundation
import AfterTalkClient
import Utilities

extension BackupService {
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

        let quadraSnaps = Self.demoQuadraSnapshots(job: quadraJob, now: now)

        let g4Snaps = Self.demoG4Snapshots(job: g4Job, now: now)

        let se30Snaps = Self.demoSE30Snapshots(job: se30Job, now: now)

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

    /// Backups of the SE/30, the last of them overdue.
    private static func demoSE30Snapshots(job se30Job: AFPBackupJobConfig, now: Date) -> [AFPBackupSnapshotManifest] {
        let se30Snaps: [AFPBackupSnapshotManifest] = [
            AFPBackupSnapshotManifest(
                id: "2026-12-25_091502",
                jobID: se30Job.id,
                jobName: se30Job.name,
                serverName: "Macintosh SE/30",
                volumeName: "Internal 40MB",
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
        return se30Snaps
    }

    /// The Power Mac G4, whose next backup is running.
    private static func demoG4Snapshots(job g4Job: AFPBackupJobConfig, now: Date) -> [AFPBackupSnapshotManifest] {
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
        return g4Snaps
    }

    /// Three daily backups of the Quadra.
    private static func demoQuadraSnapshots(job quadraJob: AFPBackupJobConfig, now: Date) -> [AFPBackupSnapshotManifest] {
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
        return quadraSnaps
    }
}
