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
import Utilities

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

    @Option(name: .shortAndLong, help: "TCP port number (default: 548)")
    var port: UInt16 = 548

    @Option(name: .long, help: "Transport: tcp, ethertalk, ltoudp, tashtalk, or aurp (auto-detected from host)")
    var transport: String?

    @Flag(name: .long, help: "Shortcut for --transport ltoudp (LocalTalk over UDP 239.192.76.84:1954)")
    var ltoudp: Bool = false

    @Option(name: .long, help: "LToUDP multicast group (default: 239.192.76.84)")
    var ltoudpGroup: String = LToUDPConstants.defaultMulticastGroup

    @Option(name: .long, help: "LToUDP multicast port (default: 1954)")
    var ltoudpPort: UInt16 = LToUDPConstants.defaultPort

    @Option(name: .long, help: "TashTalk USB serial device path (implies --transport tashtalk)")
    var serialDevice: String?

    @Option(name: .long, help: "AURP tunnel peer host[:port] (implies --transport aurp, default port 387)")
    var aurp: String?

    @Option(name: .long, help: "Local UDP port for AURP peering (default: 387)")
    var aurpLocalPort: UInt16 = AURPConstants.defaultPort

    @Option(name: [.short, .long], help: "Ethernet interface for EtherTalk (default: auto)")
    var interface: String?

    @Option(name: .long, help: "Local AppleTalk node ID for ethertalk/ltoudp (default: auto)")
    var localNode: UInt8?

    @Option(name: .shortAndLong, help: "Username for authentication")
    var user: String?

    @Option(name: [.customShort("P"), .long], help: "Password (prefer --password-stdin or AFTERTALK_PASSWORD env var)")
    var pass: String?

    @Flag(name: .long, help: "Read password from stdin (avoids exposing password in process arguments)")
    var passwordStdin: Bool = false

    @Flag(name: .shortAndLong, help: "Connect as guest")
    var guest: Bool = false

    @Option(name: .long, help: "Explicit UAM override (guest, cleartext, randnum, 2way, dhcast128, dhx2)")
    var uam: String?

    @Option(name: .shortAndLong, help: "AFP volume name to back up (defaults to first volume on server)")
    var volume: String?

    @Option(name: .long, help: "Volume password for password-protected AFP volumes (or AFTERTALK_VOLUME_PASSWORD)")
    var volumePassword: String?

    @Option(name: .long, help: "Remote folder subpath inside the volume (default: /)")
    var path: String = "/"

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
        if let t = transport?.lowercased(),
           t != "tcp" && t != "ethertalk" && t != "ltoudp" && t != "tashtalk" && t != "aurp" {
            throw ValidationError("Invalid --transport '\(t)'. Use tcp, ethertalk, ltoudp, tashtalk, or aurp.")
        }
        if let sched = schedule {
            guard let parsed = AFPBackupScheduleInterval.parse(sched), parsed != .manual else {
                throw ValidationError("Invalid --schedule '\(sched)'. Use 'hourly', 'daily', or 'weekly'.")
            }
        }
        if let uam, AFPCommand.Connect.parseLoginMethod(uam) == nil {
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

        // Resolve credentials safely (env var / --password-stdin / --pass)
        let resolvedPassword: String?
        if guest {
            resolvedPassword = nil
        } else if passwordStdin {
            guard let stdinPass = await TerminalHelpers.readPasswordFromStdinAsync() else {
                throw ValidationError("Failed to read password from stdin.")
            }
            resolvedPassword = stdinPass
        } else if let explicitPass = pass {
            resolvedPassword = explicitPass
        } else {
            resolvedPassword = ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"]
        }

        let resolvedVolPassword = volumePassword
            ?? ProcessInfo.processInfo.environment["AFTERTALK_VOLUME_PASSWORD"]

        let jobConfig = try buildJobConfig(
            host: targetHost,
            destinationPath: resolvedDest,
            interval: parsedInterval
        )
        let credentials = AFPBackupCredentials(
            password: resolvedPassword,
            volumePassword: resolvedVolPassword
        )

        let serviceFactory = try parent.root.globalOptions.makeServiceFactory()
        let sessionOpener = Self.makeSessionOpener(factory: serviceFactory)
        let manager = AFPBackupManager(
            configURL: nil,
            credentialsStore: nil,
            pollInterval: .seconds(15),
            sessionOpener: sessionOpener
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

        if manifest.status == .failed {
            throw ExitCode(1)
        }
    }

    // MARK: - List Snapshots

    private func runListSnapshots(destinationPath: String, interval: AFPBackupScheduleInterval) async {
        let snapshots = await AFPBackupEngine.listSnapshots(in: destinationPath)
        let dummyJob = AFPBackupJobConfig(
            name: name ?? URL(fileURLWithPath: destinationPath).lastPathComponent,
            transport: AFPBackupTransportConfig(host: host ?? "local"),
            volumeName: volume ?? "",
            destinationPath: destinationPath,
            interval: interval == .manual && overdueHours != nil ? .daily : interval,
            overdueAfterSeconds: overdueHours.map { $0 * 3600.0 }
        )
        let health = AFPBackupHealthEvaluator.evaluate(
            job: dummyJob,
            snapshots: snapshots,
            isRunning: false,
            activeProgress: nil,
            lastError: nil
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
                snapshots: snapshots.map { $0.withoutEntries() }
            )
            printJSON(payload)
            return
        }

        print("Backup destination: \(destinationPath)")
        print("Health: \(health.health.displayName)")
        if let warning = health.overdueWarning {
            print("Warning: \(warning)")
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
            print("Starting scheduled incremental AFP backup (\(interval.displayName)) for '\(job.name)' -> \(job.destinationPath)")
            print("Press Ctrl-C to stop.")
        }

        while !Task.isCancelled {
            do {
                let manifest = try await manager.runBackupNow(
                    jobID: job.id,
                    dryRun: dryRun,
                    credentials: credentials
                )
                printManifestSummary(manifest)
            } catch is CancellationError {
                break
            } catch {
                Self.writeStderr("Backup run failed: \(error.localizedDescription)\n")
            }

            if !json {
                print("Next backup in \(AFPBackupHealthEvaluator.formatElapsedBrief(seconds)).")
            }
            try await Task.sleep(for: .seconds(seconds))
        }
    }

    // MARK: - Helpers

    private func buildJobConfig(
        host: String,
        destinationPath: String,
        interval: AFPBackupScheduleInterval
    ) throws -> AFPBackupJobConfig {
        let transportMode: String
        let resolvedInterface: String?

        if let aurpSpec = aurp {
            transportMode = "aurp"
            resolvedInterface = aurpSpec.lowercased().hasPrefix(AURPConstants.interfacePrefix)
                ? aurpSpec
                : "aurp://\(aurpSpec)"
        } else if let ser = serialDevice {
            transportMode = "tashtalk"
            resolvedInterface = ser
        } else if let iface = interface, TashTalkConstants.isTashTalkInterface(iface) {
            transportMode = "tashtalk"
            resolvedInterface = iface
        } else if ltoudp {
            transportMode = "ltoudp"
            resolvedInterface = LToUDPConstants.interfaceString(group: ltoudpGroup, port: ltoudpPort)
        } else {
            let detected = transport?.lowercased() ?? NetworkInterfaces.detectTransport(from: host)
            transportMode = detected
            if detected == "ltoudp" {
                resolvedInterface = interface ?? LToUDPConstants.interfaceString(group: ltoudpGroup, port: ltoudpPort)
            } else {
                resolvedInterface = interface
            }
        }

        let isGuestMode = guest || (user == nil && uam?.lowercased() != "cleartext" && uam?.lowercased() != "randnum" && uam?.lowercased() != "2way" && uam?.lowercased() != "dhcast128" && uam?.lowercased() != "dhx2")

        let displayName = name ?? {
            if let v = volume, !v.isEmpty {
                return "\(host) — \(v)"
            }
            return host
        }()

        return AFPBackupJobConfig(
            name: displayName,
            transport: AFPBackupTransportConfig(
                transportType: transportMode,
                host: host,
                port: port,
                interface: resolvedInterface,
                localNode: localNode,
                uam: uam
            ),
            isGuest: isGuestMode,
            username: user ?? "",
            volumeName: volume ?? "",
            remoteSubpath: path,
            destinationPath: destinationPath,
            interval: interval,
            enabled: true,
            maxSnapshotsToKeep: keep,
            overdueAfterSeconds: overdueHours.map { $0 * 3600.0 },
            includeSystemFolders: includeSystemFolders
        )
    }

    private static func makeSessionOpener(factory: any ServiceFactory) -> AFPBackupSessionOpener {
        return { job, credentials in
            let tx = job.transport
            let lowerTx = tx.transportType.lowercased()
            let networkTransport: NetworkTransport
            let serverAddress: AppleTalkAddress?

            if lowerTx == "tcp" || lowerTx.isEmpty {
                networkTransport = .tcp(host: tx.host, port: tx.port)
                serverAddress = nil
            } else {
                let addr = try AddressParser.parseAddress(tx.host)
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

            let session = AFPSession(
                config: AFPSessionConfig(
                    transport: networkTransport,
                    username: job.isGuest ? nil : job.username,
                    password: job.isGuest ? nil : credentials.password,
                    initialVolume: nil,
                    readOnly: true
                ),
                transport: afpTransport
            )
            try await session.connect()
            let method = tx.uam.flatMap(AFPCommand.Connect.parseLoginMethod)
            let password = credentials.password ?? ""
            if job.isGuest || job.username.isEmpty || method == .guest {
                try await session.loginGuest()
            } else if let method {
                let userBytes = Array(MacRomanCodec.encode(job.username) ?? Data(job.username.utf8))
                let passwordBytes = Array(MacRomanCodec.encode(password) ?? Data(password.utf8))
                try await session.login(method: method, user: userBytes, password: passwordBytes)
            } else {
                try await explainingCleartextRefusal(repeatWith: "--uam cleartext") {
                    try await session.login(username: job.username, password: password)
                }
            }
            return session
        }
    }

    private func printManifestSummary(_ manifest: AFPBackupSnapshotManifest) {
        if json {
            printJSON(manifest)
            return
        }

        let header = manifest.status == .dryRun
            ? "Dry-run incremental backup complete"
            : "Incremental backup \(manifest.status.displayName.lowercased())"
        print("\(header): \(manifest.serverName) / \(manifest.volumeName)")
        if manifest.status != .dryRun {
            print("  Snapshot:    \(manifest.snapshotPath)")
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
                print("    - \(err.relativePath): \(err.message)")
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
