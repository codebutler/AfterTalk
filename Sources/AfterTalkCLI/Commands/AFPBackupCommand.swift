// AFPBackupCommand.swift
// AfterTalkCLI
//
// `aft afp backup` — one-shot and scheduled incremental AFP pull-backups for
// vintage Macs, preserving data forks, resource forks, 32-byte FinderInfo,
// Type/Creator codes, and creation/modification dates into timestamped snapshots.

import ArgumentParser
import Foundation
import Logging
import AFPProtocol
import AFPSession
import AfterTalkClient
import AppleTalkCore
import Shared
import ClassicMacFormats

struct AFPBackupCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "backup",
        abstract: "Run incremental AFP pull-backups into timestamped local snapshots",
        discussion: """
        Connects to a vintage Mac AFP server (over TCP/IP, EtherTalk, LToUDP, TashTalk, or AURP)
        and backs up changed files into timestamped local snapshot directories while preserving
        data forks, resource forks, 32-byte FinderInfo, Type/Creator codes, and timestamps.

        Unchanged files (matching AFP modification date, fork lengths, and FinderInfo) are
        hard-linked from the previous snapshot so every snapshot is fully browseable while
        staying fast and space-efficient. Ideal for cron jobs or headless Raspberry Pi setups.
        """
    )

    @OptionGroup var parent: AFPCommand

    // MARK: - Connection Options

    @Option(
        name: [.customShort("H"), .long],
        help: "AFP server hostname/IP (tcp) or AppleTalk net.node.socket (ethertalk/ltoudp/tashtalk/aurp)"
    )
    var host: String?

    @OptionGroup var connection: AFPConnectionOptions
    @OptionGroup var login: AFPLoginOptions

    @Option(name: .long, help: "Explicit UAM override (guest, cleartext, randnum, 2way, dhcast128, dhx2)")
    var uam: String?

    @Option(name: .shortAndLong, help: "AFP volume name to back up (defaults to first volume on server)")
    var volume: String?

    @Option(name: .long, help: "Remote folder subpath inside the volume (default: /)")
    var path: String?

    // MARK: - Backup Options

    @Option(name: [.customShort("d"), .long], help: "Local destination directory for timestamped snapshots")
    var dest: String

    @Flag(name: .long, help: "Scan and compare against previous snapshot without writing files")
    var dryRun: Bool = false

    @Flag(name: .long, help: "List existing snapshots and overdue health in --dest and exit")
    var listSnapshots: Bool = false

    @Option(name: .long, help: "Run continuously on a schedule: hourly, daily, or weekly")
    var schedule: String?

    @Option(name: .long, help: "Maximum number of completed snapshots to keep (prunes older snapshots)")
    var keep: Int?

    @Option(name: .long, help: "Custom overdue warning threshold in hours (for --list-snapshots)")
    var overdueHours: Double?

    @Flag(name: .long, help: "Include Classic Mac hidden root system folders (Trash, Desktop Folder, etc.)")
    var includeSystemFolders: Bool = false

    @Option(name: .long, help: "Optional human-readable label for this backup target")
    var name: String?

    @Flag(name: .long, help: "Emit machine-readable JSON output")
    var json: Bool = false

    // MARK: - Validation

    func validate() throws {
        let trimmedDest = dest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDest.isEmpty else {
            throw ValidationError("--dest <directory> cannot be empty.")
        }
        if !listSnapshots {
            guard let h = host?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty else {
                throw ValidationError("--host is required unless --list-snapshots is specified.")
            }
        }
        if let sched = schedule {
            guard let parsed = AFPBackupScheduleInterval.parse(sched), parsed != .manual else {
                throw ValidationError("Invalid --schedule '\(sched)'. Use 'hourly', 'daily', or 'weekly'.")
            }
        }
        if let uam, AFPLoginMethod(name: uam) == nil {
            throw ValidationError("Invalid --uam '\(uam)'. Use guest, cleartext, randnum, 2way, dhcast128, or dhx2.")
        }
        if let k = keep, k < 1 {
            throw ValidationError("--keep must be at least 1.")
        }
        if let oh = overdueHours, oh <= 0 {
            throw ValidationError("--overdue-hours must be positive.")
        }
    }

    // MARK: - Execution

    func run() async throws {
        parent.root.globalOptions.configureLogging()

        let resolvedDest = NSString(string: dest).expandingTildeInPath
        let parsedInterval: AFPBackupScheduleInterval = schedule.flatMap(AFPBackupScheduleInterval.parse) ?? .manual

        // Mode 1: List existing snapshots & overdue health
        if listSnapshots {
            await runListSnapshots(destinationPath: resolvedDest, interval: parsedInterval)
            return
        }

        guard let targetHost = host?.trimmingCharacters(in: .whitespacesAndNewlines), !targetHost.isEmpty else {
            throw ValidationError("--host is required.")
        }

        // Resolve credentials safely (--password-stdin / env var)
        let resolvedPassword = login.guest ? nil : try await login.givenPassword()
        let resolvedVolPassword = ProcessInfo.processInfo.environment["AFTERTALK_VOLUME_PASSWORD"]

        let jobConfig = try buildJobConfig(
            host: targetHost,
            destinationPath: resolvedDest,
            interval: parsedInterval
        )
        let credentials = AFPBackupCredentials(
            password: resolvedPassword,
            volumePassword: resolvedVolPassword
        )

        let openSession = AFPBackupManager.sessionOpener(factory: try parent.root.globalOptions.serviceFactory())
        let manager = AFPBackupManager(
            configURL: nil,
            destinationNotes: AFPBackupManager.defaultDestinationNotes(),
            credentialsStore: nil,
            pollInterval: .seconds(15),
            sessionOpener: { job, credentials in
                try await explainingCleartextRefusal(repeatWith: "--uam cleartext") {
                    try await openSession(job, credentials)
                }
            }
        )

        // Mode 2: Scheduled continuous daemon loop
        if parsedInterval != .manual {
            try await runScheduledLoop(
                manager: manager,
                job: jobConfig,
                credentials: credentials,
                interval: parsedInterval
            )
            return
        }

        // Mode 3: One-shot incremental backup
        let emitJSON = json
        let progressReporter: @Sendable (AFPBackupProgress) -> Void = { prog in
            guard !emitJSON else { return }
            switch prog.phase {
            case .connecting:
                Self.writeStderr("Connecting to \(jobConfig.transport.endpointDescription)...\n")
            case .scanning:
                if prog.filesScanned == 0 || prog.filesScanned % 25 == 0 {
                    Self.writeStderr("\rScanning volume: \(prog.filesScanned) files found...")
                }
            case .backingUp:
                let total = max(1, prog.totalFiles)
                Self.writeStderr(
                    "\rBacking up [\(prog.filesProcessed)/\(total)] copied: \(prog.filesCopied) unchanged: \(prog.filesSkipped) (\(Self.formatBytes(prog.bytesTransferred)))"
                )
            case .finalizing:
                Self.writeStderr("\rFinalizing snapshot...                                                \n")
            }
        }

        let manifest = try await manager.runAdHocBackup(
            config: jobConfig,
            credentials: credentials,
            dryRun: dryRun,
            progress: progressReporter
        )

        printManifestSummary(manifest)

        // Cron and systemd only see the exit code.
        switch manifest.status {
        case .completed, .dryRun: break
        case .failed, .cancelled: throw ExitCode(1)
        case .completedWithErrors: throw ExitCode(2)
        }
    }

    // MARK: - List Snapshots

    private func runListSnapshots(destinationPath: String, interval: AFPBackupScheduleInterval) async {
        let snapshots = await AFPBackupEngine.listSnapshots(in: destinationPath)
        let health = AFPBackupHealthEvaluator.evaluateFolder(
            name: name ?? URL(fileURLWithPath: destinationPath).lastPathComponent,
            destinationPath: destinationPath,
            snapshots: snapshots,
            host: host?.trimmingCharacters(in: .whitespacesAndNewlines),
            // 548 is also the value without `--port`. It counts only together with a server.
            port: host == nil && connection.port == 548 ? nil : connection.port,
            volume: volume,
            folder: path,
            interval: interval == .manual && overdueHours != nil ? .daily : interval,
            overdueAfterSeconds: overdueHours.map { $0 * 3600.0 }
        )

        if json {
            struct ListOutput: Encodable {
                let destination: String
                let health: String
                let overdueWarning: String?
                let snapshotCount: Int
                let snapshots: [AFPBackupSnapshotManifest]
            }
            let payload = ListOutput(
                destination: destinationPath,
                health: health.health.rawValue,
                overdueWarning: health.overdueWarning,
                snapshotCount: snapshots.count,
                snapshots: snapshots
            )
            printJSON(payload)
            return
        }

        print("Backup destination: \(destinationPath)")
        print("Health: \(health.health.displayName)")
        if let warning = health.overdueWarning {
            printLine("Warning: \(warning)")
        }
        if snapshots.isEmpty {
            print("No snapshots found.")
            return
        }

        print("")
        print("SNAPSHOT              STATUS                  COPIED  LINKED  TRANSFERRED   DURATION")
        for snap in snapshots {
            let idPad = snap.id.padding(toLength: 21, withPad: " ", startingAt: 0)
            let statusPad = snap.status.displayName.padding(toLength: 23, withPad: " ", startingAt: 0)
            let copiedPad = String(snap.filesCopied).padding(toLength: 7, withPad: " ", startingAt: 0)
            let skippedPad = String(snap.filesSkipped).padding(toLength: 7, withPad: " ", startingAt: 0)
            let bytesPad = Self.formatBytes(snap.bytesTransferred).padding(toLength: 13, withPad: " ", startingAt: 0)
            let durStr = String(format: "%.1fs", snap.durationSeconds)
            print("\(idPad) \(statusPad) \(copiedPad) \(skippedPad) \(bytesPad) \(durStr)")
        }
    }

    // MARK: - Scheduled Daemon Loop

    private func runScheduledLoop(
        manager: AFPBackupManager,
        job: AFPBackupJobConfig,
        credentials: AFPBackupCredentials,
        interval: AFPBackupScheduleInterval
    ) async throws {
        _ = try await manager.upsertJob(job, credentials: credentials)
        guard let seconds = interval.intervalSeconds else { return }

        if !json {
            printLine("Starting scheduled incremental AFP backup (\(interval.displayName)) for '\(job.name)' -> \(job.destinationPath)")
            print("Press Ctrl-C to stop.")
        }

        var failures = 0
        while !Task.isCancelled {
            do {
                let manifest = try await manager.runBackupNow(
                    jobID: job.id,
                    dryRun: dryRun,
                    credentials: credentials
                )
                printManifestSummary(manifest)
                failures = manifest.status.countsAsSuccess ? 0 : failures + 1
            } catch is CancellationError {
                break
            } catch {
                Self.writeStderr("Backup run failed: \(error.localizedDescription)\n")
                failures += 1
            }

            let pause = failures == 0 ? seconds : AFPBackupManager.retryDelay(afterFailures: failures, cadence: seconds)
            if !json {
                print("\(failures == 0 ? "Next backup" : "Next try") in \(AFPBackupHealthEvaluator.formatElapsedBrief(pause)).")
            }
            try await Task.sleep(for: .seconds(pause))
        }
    }

    // MARK: - Helpers

    private func buildJobConfig(
        host: String,
        destinationPath: String,
        interval: AFPBackupScheduleInterval
    ) throws -> AFPBackupJobConfig {
        let network = try connection.endpoint(host: host).transport
        let method = uam.flatMap(AFPLoginMethod.init(name:))
        let isGuestMode = login.guest || method == .guest || (login.user == nil && method == nil)

        let displayName = name ?? {
            if let v = volume, !v.isEmpty {
                return "\(host) — \(v)"
            }
            return host
        }()

        let transport = AFPBackupTransportConfig(
            transportType: network.typeName,
            host: host,
            port: connection.port,
            interface: network.appleTalkInterface,
            localNode: connection.localNode,
            uam: uam
        )
        return AFPBackupJobConfig(
            // Old snapshots are found and pruned by this ID, also after a restart.
            id: AFPBackupJobConfig.stableID(
                transport: transport, username: isGuestMode ? "" : login.user ?? "", volumeName: volume ?? "",
                remoteSubpath: path ?? "/", destinationPath: destinationPath
            ),
            name: displayName,
            transport: transport,
            isGuest: isGuestMode,
            username: login.user ?? "",
            volumeName: volume ?? "",
            remoteSubpath: path ?? "/",
            destinationPath: destinationPath,
            interval: interval,
            enabled: true,
            maxSnapshotsToKeep: keep,
            overdueAfterSeconds: overdueHours.map { $0 * 3600.0 },
            includeSystemFolders: includeSystemFolders
        )
    }

    private func printManifestSummary(_ manifest: AFPBackupSnapshotManifest) {
        if json {
            printJSON(manifest)
            return
        }

        let header = manifest.status == .dryRun
            ? "Dry-run incremental backup complete"
            : "Incremental backup \(manifest.status.displayName.lowercased())"
        printLine("\(header): \(manifest.serverName) / \(manifest.volumeName)")
        if manifest.status != .dryRun {
            printLine("  Snapshot:    \(manifest.snapshotPath)")
        }
        if let prev = manifest.previousSnapshotID {
            print("  Baseline:    \(prev)")
        }
        print("  Copied:      \(manifest.filesCopied) file(s) (\(Self.formatBytes(manifest.bytesTransferred)))")
        print("  Unchanged:   \(manifest.filesSkipped) file(s) hard-linked")
        print("  Total size:  \(Self.formatBytes(manifest.totalLogicalBytes)) across \(manifest.totalFiles) file(s)")
        print("  Duration:    \(String(format: "%.2fs", manifest.durationSeconds))")
        if !manifest.errors.isEmpty {
            print("  Errors (\(manifest.errors.count)):")
            for err in manifest.errors.prefix(10) {
                printLine("    - \(err.relativePath): \(err.message)")
            }
        }
    }

    private func printJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(value),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }

    private static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024.0 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }
}
