// AFPBackupEngine.swift
// AfterTalkClient
//
// Incremental AFP pull-backup engine with lossless Classic Mac metadata
// preservation (data fork, resource fork, 32-byte FinderInfo, Type/Creator,
// creation & modification dates), hard-linked timestamped snapshots, and
// non-blocking filesystem I/O off Swift's cooperative thread pool.

public import Foundation
import AFPProtocol
public import AFPSession
import Logging
import Shared
import Utilities

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Off-Pool Filesystem I/O Helper

/// Runs blocking filesystem operations on a dedicated serial `DispatchQueue`
/// so bulk backup snapshot I/O never starves Swift's cooperative thread pool.
enum AFPBackupDiskIO {
    #if !os(WASI)
    private static let queue = DispatchQueue(
        label: "com.codebutler.aftertalk.backup.diskio",
        qos: .utility
    )
    #endif

    static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        #if os(WASI)
        return try work()
        #else
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        #endif
    }
}

// MARK: - Incremental AFP Pull-Backup Engine

/// Executes one-shot incremental AFP pull-backups into timestamped local snapshots.
///
/// Snapshot directory layout under `config.destinationPath`:
/// ```text
/// <destinationPath>/
///   .latest-snapshot          # Text pointer to latest completed snapshot ID
///   latest -> 2026-12-28_223508   # Best-effort POSIX symlink to latest completed snapshot
///   2026-12-28_223508/
///     manifest.json           # JSON manifest (counts, bytes, errors, per-file metadata)
///     <VolumeName>/           # Browseable hierarchy of backed-up files (with xattrs / ._ sidecars)
/// ```
///
/// Unchanged files (matching AFP modification timestamp, data fork length, resource fork
/// length, and 32-byte FinderInfo against the previous snapshot's manifest) are hard-linked
/// from the previous snapshot (along with any `._` AppleDouble sidecar on Linux/non-Darwin),
/// falling back to a local file copy if the destination filesystem does not support hard links.
public enum AFPBackupEngine {
    private static let logger = Logger(label: "com.codebutler.aftertalk.backup.engine")

    private static func makeJSONEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }

    private static func makeJSONDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    // MARK: - Snapshot Discovery & Manifest Loading

    /// Lists the valid snapshot manifests stored inside `destinationPath`, newest first.
    ///
    /// Several jobs may share a destination. With `jobID`, only that job's snapshots are listed.
    public static func listSnapshots(
        in destinationPath: String,
        jobID: String? = nil
    ) async -> [AFPBackupSnapshotManifest] {
        (try? await AFPBackupDiskIO.run {
            Self.listSnapshotsSync(in: destinationPath).filter { jobID == nil || $0.jobID == jobID }
        }) ?? []
    }

    /// Synchronous snapshot scanner (called on `AFPBackupDiskIO.queue`).
    static func listSnapshotsSync(in destinationPath: String) -> [AFPBackupSnapshotManifest] {
        let fm = FileManager.default
        let destURL = URL(fileURLWithPath: destinationPath, isDirectory: true)
        guard let children = try? fm.contentsOfDirectory(
            at: destURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let decoder = makeJSONDecoder()
        var manifests: [AFPBackupSnapshotManifest] = []
        for child in children {
            let name = child.lastPathComponent
            // Ignore in-progress staging directories and the convenience `latest` symlink.
            if name.hasPrefix(".in-progress-") || name == "latest" {
                continue
            }
            // Skip symbolic links so `latest` never duplicates its target snapshot.
            if let attrs = try? fm.attributesOfItem(atPath: child.path),
               let fileType = attrs[.type] as? FileAttributeType,
               fileType == .typeSymbolicLink {
                continue
            }
            let manifestURL = child.appendingPathComponent(AFPBackupSnapshotManifest.manifestFilename)
            guard let data = try? Data(contentsOf: manifestURL),
                  var manifest = try? decoder.decode(AFPBackupSnapshotManifest.self, from: data) else {
                continue
            }
            manifest.snapshotPath = child.path
            manifests.append(manifest)
        }

        return manifests.sorted { lhs, rhs in
            if lhs.completedAt != rhs.completedAt {
                return lhs.completedAt > rhs.completedAt
            }
            return lhs.id > rhs.id
        }
    }

    /// What a snapshot is a copy of. Files are only reused between snapshots of the same source.
    struct SnapshotSource: Equatable {
        let serverName: String
        let volumeName: String
        let remoteSubpath: String

        func matches(_ manifest: AFPBackupSnapshotManifest) -> Bool {
            manifest.serverName == serverName
                && manifest.volumeName == volumeName
                && manifest.remoteSubpath == remoteSubpath
        }
    }

    /// The snapshots whose files the next run may reuse, oldest first: the latest usable one of
    /// this source, and a later run that broke off, if there is one.
    static func findReusableSnapshotsSync(
        in destinationPath: String,
        source: SnapshotSource
    ) -> [AFPBackupSnapshotManifest] {
        let snapshots = listSnapshotsSync(in: destinationPath).filter { source.matches($0) }
        guard let baseline = snapshots.firstIndex(where: { $0.status.isUsableAsBaseline }) else {
            return snapshots.first(where: { $0.status == .failed }).map { [$0] } ?? []
        }
        let interrupted = snapshots[..<baseline].first(where: { $0.status == .failed })
        return [snapshots[baseline]] + (interrupted.map { [$0] } ?? [])
    }

    // MARK: - Executing an Incremental Pull-Backup

    /// Executes an incremental AFP pull-backup using an already connected and logged-in `AFPSession`.
    ///
    /// - Parameters:
    ///   - session: Connected, authenticated `AFPSession`. If the requested volume is not already
    ///     open, this method resolves and opens it.
    ///   - config: Backup job configuration (volume, remote subpath, local destination, retention).
    ///   - volumePassword: Optional password for password-protected AFP volumes.
    ///   - dryRun: When `true`, scans and diffs against the previous snapshot without writing files
    ///     or creating a snapshot directory on disk.
    ///   - now: Snapshot start timestamp (injectable for deterministic tests).
    ///   - progress: Optional progress callback invoked across scan and transfer phases.
    /// - Returns: The completed `AFPBackupSnapshotManifest`.
    public static func runBackup(
        session: AFPSession,
        config: AFPBackupJobConfig,
        volumePassword: String? = nil,
        dryRun: Bool = false,
        now: Date = Date(),
        progress: (@Sendable (AFPBackupProgress) -> Void)? = nil
    ) async throws -> AFPBackupSnapshotManifest {
        let destPath = config.destinationPath.afpTrimmedASCII()
        guard !destPath.isEmpty else {
            throw AFPBackupError.invalidConfiguration("Destination path cannot be empty.")
        }

        // 1. Resolve & open target AFP volume.
        let serverName = await session.serverName
        let resolvedVolumeName: String
        if !config.volumeName.afpTrimmedASCII().isEmpty {
            resolvedVolumeName = config.volumeName.afpTrimmedASCII()
            try await session.openVolume(resolvedVolumeName, password: volumePassword)
        } else {
            let volumes = try await session.listVolumes()
            guard let first = volumes.first else {
                throw AFPBackupError.volumeNotFound("(no volumes available)")
            }
            resolvedVolumeName = first.name
            try await session.openVolume(resolvedVolumeName, password: volumePassword)
        }

        guard let volumeID = await session.activeVolumeID else {
            throw AFPBackupError.volumeNotFound(resolvedVolumeName)
        }

        let normalizedSubpath = normalizeRemoteSubpath(config.remoteSubpath)
        let contentSubdir = sanitizeLocalComponent(resolvedVolumeName, fallback: "Volume")

        // 2. Load previous baseline manifest (off cooperative pool).
        let effectiveServerName = serverName.isEmpty ? config.transport.host : serverName
        let source = SnapshotSource(
            serverName: effectiveServerName,
            volumeName: resolvedVolumeName,
            remoteSubpath: normalizedSubpath
        )
        let reusableSnapshots: [AFPBackupSnapshotManifest] = try await AFPBackupDiskIO.run {
            if !dryRun {
                try FileManager.default.createDirectory(
                    atPath: destPath,
                    withIntermediateDirectories: true
                )
                Self.removeAbandonedStagingDirectoriesSync(in: destPath, now: now)
            }
            return Self.findReusableSnapshotsSync(in: destPath, source: source)
        }
        let previousManifest = reusableSnapshots.last

        /// A file in an earlier snapshot.
        struct PreviousCopy: Sendable {
            let record: AFPBackupFileRecord
            let url: URL
        }
        var previousCopies: [String: PreviousCopy] = [:]
        for snapshot in reusableSnapshots {
            let contentRoot = URL(fileURLWithPath: snapshot.snapshotPath, isDirectory: true)
                .appendingPathComponent(snapshot.contentSubdirectory, isDirectory: true)
            for record in snapshot.entries where record.action == .copied || record.action == .linked {
                previousCopies[record.remotePath] = PreviousCopy(
                    record: record,
                    url: contentRoot.appendingPathComponent(record.relativePath, isDirectory: false)
                )
            }
        }

        // 3. Scan remote volume / subpath via DirectoryScanner.
        progress?(AFPBackupProgress(
            jobID: config.id,
            jobName: config.name,
            phase: .scanning
        ))

        let snapshotID = dryRun
            ? makeSnapshotID(from: now, existingDestination: destPath)
            : try await AFPBackupDiskIO.run { try reserveSnapshotID(from: now, destination: destPath) }
        let stagingDirURL = URL(fileURLWithPath: destPath, isDirectory: true)
            .appendingPathComponent(".in-progress-\(snapshotID)", isDirectory: true)
        let finalSnapshotURL = URL(fileURLWithPath: destPath, isDirectory: true)
            .appendingPathComponent(snapshotID, isDirectory: true)
        let stagingContentRoot = stagingDirURL.appendingPathComponent(contentSubdir, isDirectory: true)

        let scanProgressHandler = ClosureScanProgressHandler { update in
            progress?(AFPBackupProgress(
                jobID: config.id,
                jobName: config.name,
                phase: .scanning,
                filesScanned: update.fileCount
            ))
        }

        let scan: DirectoryScan
        do {
            scan = try await DirectoryScanner.scan(
                session: session,
                remotePath: normalizedSubpath,
                localBasePath: stagingContentRoot.path,
                skipSystemFolders: !config.includeSystemFolders,
                progress: scanProgressHandler
            )
        } catch {
            if !dryRun {
                try? await AFPBackupDiskIO.run { try FileManager.default.removeItem(at: stagingDirURL) }
            }
            throw error
        }

        // 4. Plan incremental actions (copy vs hard-link unchanged).
        struct PlannedEntry: Sendable {
            let entry: FileEntry
            let relativePath: String
            let localURL: URL
            let modTimestamp: Int64?
            let createTimestamp: Int64?
            let finderInfoHex: String?
            let fileType: String?
            let fileCreator: String?
            let previousFileURL: URL?
        }

        let previousByRemotePath = previousCopies
        let localPaths = LocalPathPlan(directories: scan.directoryComponents)
        let plannedEntries: [PlannedEntry] = try await AFPBackupDiskIO.run {
            var localPaths = localPaths
            let fm = FileManager.default
            var result: [PlannedEntry] = []
            result.reserveCapacity(scan.files.count)

            for entry in scan.files {
                let relPath = localPaths.addFile(entry.fileName, in: entry.dirPath)
                let localURL = stagingContentRoot.appendingPathComponent(relPath, isDirectory: false)
                let modTS = entry.modificationDate.map { Int64($0.timeIntervalSince1970.rounded()) }
                let createTS = entry.creationDate.map { Int64($0.timeIntervalSince1970.rounded()) }
                let fiData = entry.finderInfo?.data
                let fiHex: String? = (fiData != nil && fiData!.count >= 32)
                    ? Data(fiData!.prefix(32)).afpLowercaseHexString()
                    : nil
                let fType: String? = entry.finderInfo.flatMap { $0.fileType.value != 0 ? $0.fileType.description.nilIfEmpty : nil }
                let fCreator: String? = entry.finderInfo.flatMap { $0.creator.value != 0 ? $0.creator.description.nilIfEmpty : nil }

                var prevMatchURL: URL? = nil
                if let previous = previousByRemotePath[entry.relativePath],
                   previous.record.matchesRemote(
                       dataForkLength: entry.dataSize,
                       resourceForkLength: entry.rsrcSize,
                       modificationTimestamp: modTS,
                       finderInfoHex: fiHex
                   ),
                   fm.fileExists(atPath: previous.url.path) {
                    prevMatchURL = previous.url
                }

                result.append(PlannedEntry(
                    entry: entry,
                    relativePath: relPath,
                    localURL: localURL,
                    modTimestamp: modTS,
                    createTimestamp: createTS,
                    finderInfoHex: fiHex,
                    fileType: fType,
                    fileCreator: fCreator,
                    previousFileURL: prevMatchURL
                ))
            }
            return result
        }

        let totalBytesToTransfer: Int64 = plannedEntries.reduce(0) { acc, item in
            item.previousFileURL == nil ? acc.saturatingAdd(item.entry.totalSize) : acc
        }

        // 5. Prepare staging directory hierarchy (unless dryRun).
        var directoriesCreated = 0
        if !dryRun {
            let dirsToCreate = localPaths.directoryPaths.map {
                stagingContentRoot.appendingPathComponent($0, isDirectory: true)
            }
            directoriesCreated = try await AFPBackupDiskIO.run {
                let fm = FileManager.default
                try fm.createDirectory(at: stagingContentRoot, withIntermediateDirectories: true)
                var count = 1
                for dirURL in dirsToCreate {
                    if !fm.fileExists(atPath: dirURL.path) {
                        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
                        count += 1
                    }
                }
                return count
            }
        }

        // 6. Execute per-file incremental backup (link unchanged or stream changed).
        let afpClient = await session.afpClient
        let transferService = FileTransferService(client: afpClient)
        let connectionID = ConnectionIdentity(applicationID: UUID(), generation: 1)

        var entries: [AFPBackupFileRecord] = []
        entries.reserveCapacity(plannedEntries.count)
        var errors: [AFPBackupFileError] = scan.skippedDirs.map {
            AFPBackupFileError(relativePath: $0, message: "Directory could not be enumerated")
        }

        var filesCopied = 0
        var filesSkipped = 0
        var bytesTransferred: Int64 = 0
        var totalLogicalBytes: Int64 = 0
        var wasCancelled = false
        var connectionLost = false

        /// Keeps the earlier copy of a file that could not be read this time. The record keeps
        /// the earlier size and date too, so the next run sees the difference and tries again.
        func carryForward(remotePath: String, to relativePath: String) async -> Bool {
            guard let previous = previousByRemotePath[remotePath] else { return false }
            if !dryRun {
                let target = stagingContentRoot.appendingPathComponent(relativePath, isDirectory: false)
                do {
                    try await AFPBackupDiskIO.run {
                        try Self.linkOrCopyWithSidecar(from: previous.url, to: target)
                    }
                } catch {
                    return false
                }
            }
            var record = previous.record
            record.relativePath = relativePath
            record.action = .linked
            record.bytesTransferred = 0
            entries.append(record)
            return true
        }

        /// Records a file that could not be read, and finds out whether the server is still there.
        func recordFailure(_ item: PlannedEntry, _ message: String) async {
            errors.append(AFPBackupFileError(relativePath: item.relativePath, message: message))
            if await !carryForward(remotePath: item.entry.relativePath, to: item.relativePath) {
                entries.append(AFPBackupFileRecord(
                    relativePath: item.relativePath,
                    remotePath: item.entry.relativePath,
                    dataForkLength: item.entry.dataSize,
                    resourceForkLength: item.entry.rsrcSize,
                    modificationTimestamp: item.modTimestamp,
                    creationTimestamp: item.createTimestamp,
                    finderInfoHex: item.finderInfoHex,
                    fileType: item.fileType,
                    fileCreator: item.fileCreator,
                    action: .error,
                    bytesTransferred: 0
                ))
            }
            connectionLost = await !session.isResponding()
        }

        for (index, item) in plannedEntries.enumerated() {
            if Task.isCancelled {
                wasCancelled = true
                break
            }

            let entry = item.entry
            totalLogicalBytes = totalLogicalBytes.saturatingAdd(entry.totalSize)

            progress?(AFPBackupProgress(
                jobID: config.id,
                jobName: config.name,
                phase: .backingUp,
                filesScanned: scan.files.count,
                filesProcessed: index,
                totalFiles: plannedEntries.count,
                filesCopied: filesCopied,
                filesSkipped: filesSkipped,
                bytesTransferred: bytesTransferred,
                totalBytesToTransfer: totalBytesToTransfer,
                currentFile: item.relativePath
            ))

            // Fast path: unchanged file -> hard-link (plus AppleDouble sidecar if present).
            if let prevURL = item.previousFileURL {
                if !dryRun {
                    do {
                        try await AFPBackupDiskIO.run {
                            try Self.linkOrCopyWithSidecar(from: prevURL, to: item.localURL)
                        }
                    } catch {
                        // Fall through to full copy from server if linking failed.
                        logger.warning("Hard-link fallback for \(item.relativePath): \(error.localizedDescription)")
                        let copyOutcome = await Self.copySingleFile(
                            transferService: transferService,
                            connectionID: connectionID,
                            volumeID: volumeID,
                            entry: entry,
                            destinationURL: item.localURL,
                            jobID: config.id,
                            jobName: config.name,
                            baseBytesTransferred: bytesTransferred,
                            totalBytesToTransfer: totalBytesToTransfer,
                            filesScanned: scan.files.count,
                            filesProcessed: index,
                            totalFiles: plannedEntries.count,
                            filesCopied: filesCopied,
                            filesSkipped: filesSkipped,
                            relativePath: item.relativePath,
                            progress: progress
                        )
                        switch copyOutcome {
                        case .copied(let moved):
                            filesCopied += 1
                            bytesTransferred = bytesTransferred.saturatingAdd(moved)
                            entries.append(AFPBackupFileRecord(
                                relativePath: item.relativePath,
                                remotePath: entry.relativePath,
                                dataForkLength: entry.dataSize,
                                resourceForkLength: entry.rsrcSize,
                                modificationTimestamp: item.modTimestamp,
                                creationTimestamp: item.createTimestamp,
                                finderInfoHex: item.finderInfoHex,
                                fileType: item.fileType,
                                fileCreator: item.fileCreator,
                                action: .copied,
                                bytesTransferred: moved
                            ))
                        case .cancelled:
                            wasCancelled = true
                        case .failed(let message):
                            await recordFailure(item, message)
                        }
                        if wasCancelled || connectionLost { break }
                        continue
                    }
                }

                filesSkipped += 1
                entries.append(AFPBackupFileRecord(
                    relativePath: item.relativePath,
                    remotePath: entry.relativePath,
                    dataForkLength: entry.dataSize,
                    resourceForkLength: entry.rsrcSize,
                    modificationTimestamp: item.modTimestamp,
                    creationTimestamp: item.createTimestamp,
                    finderInfoHex: item.finderInfoHex,
                    fileType: item.fileType,
                    fileCreator: item.fileCreator,
                    action: .linked,
                    bytesTransferred: 0
                ))
                continue
            }

            // Dry-run path for new/modified files.
            if dryRun {
                filesCopied += 1
                bytesTransferred = bytesTransferred.saturatingAdd(entry.totalSize)
                entries.append(AFPBackupFileRecord(
                    relativePath: item.relativePath,
                    remotePath: entry.relativePath,
                    dataForkLength: entry.dataSize,
                    resourceForkLength: entry.rsrcSize,
                    modificationTimestamp: item.modTimestamp,
                    creationTimestamp: item.createTimestamp,
                    finderInfoHex: item.finderInfoHex,
                    fileType: item.fileType,
                    fileCreator: item.fileCreator,
                    action: .wouldCopy,
                    bytesTransferred: entry.totalSize
                ))
                continue
            }

            // Copy new or modified file with full dual-fork + FinderInfo + creation/mod dates.
            let copyOutcome = await Self.copySingleFile(
                transferService: transferService,
                connectionID: connectionID,
                volumeID: volumeID,
                entry: entry,
                destinationURL: item.localURL,
                jobID: config.id,
                jobName: config.name,
                baseBytesTransferred: bytesTransferred,
                totalBytesToTransfer: totalBytesToTransfer,
                filesScanned: scan.files.count,
                filesProcessed: index,
                totalFiles: plannedEntries.count,
                filesCopied: filesCopied,
                filesSkipped: filesSkipped,
                relativePath: item.relativePath,
                progress: progress
            )

            switch copyOutcome {
            case .copied(let moved):
                filesCopied += 1
                bytesTransferred = bytesTransferred.saturatingAdd(moved)
                entries.append(AFPBackupFileRecord(
                    relativePath: item.relativePath,
                    remotePath: entry.relativePath,
                    dataForkLength: entry.dataSize,
                    resourceForkLength: entry.rsrcSize,
                    modificationTimestamp: item.modTimestamp,
                    creationTimestamp: item.createTimestamp,
                    finderInfoHex: item.finderInfoHex,
                    fileType: item.fileType,
                    fileCreator: item.fileCreator,
                    action: .copied,
                    bytesTransferred: moved
                ))
            case .cancelled:
                wasCancelled = true
            case .failed(let message):
                await recordFailure(item, message)
            }

            if wasCancelled || connectionLost { break }
        }

        if !wasCancelled {
            // Folders that could not be listed, and everything after a lost connection, keep
            // what the earlier snapshot has.
            let recorded = Set(entries.map(\.remotePath))
            var remaining: [(remotePath: String, relativePath: String)] = []
            if connectionLost {
                errors.append(AFPBackupFileError(relativePath: "", message: "The connection to the server was lost."))
                remaining += plannedEntries.map { ($0.entry.relativePath, $0.relativePath) }
            }
            let planned = Set(plannedEntries.map(\.entry.relativePath))
            let skippedPrefixes = scan.skippedDirs.map { $0 + "/" }
            if !skippedPrefixes.isEmpty {
                for (remotePath, previous) in previousByRemotePath.sorted(by: { $0.key < $1.key })
                where !planned.contains(remotePath) && skippedPrefixes.contains(where: remotePath.hasPrefix) {
                    remaining.append((remotePath, previous.record.relativePath))
                }
            }
            for file in remaining where !recorded.contains(file.remotePath) {
                _ = await carryForward(remotePath: file.remotePath, to: file.relativePath)
            }
        }

        // 7. Finalize snapshot atomically & persist manifest.json.
        progress?(AFPBackupProgress(
            jobID: config.id,
            jobName: config.name,
            phase: .finalizing,
            filesScanned: scan.files.count,
            filesProcessed: entries.count,
            totalFiles: plannedEntries.count,
            filesCopied: filesCopied,
            filesSkipped: filesSkipped,
            bytesTransferred: bytesTransferred,
            totalBytesToTransfer: totalBytesToTransfer
        ))

        let completedAt = Date()
        let status: AFPBackupSnapshotStatus
        if dryRun {
            status = .dryRun
        } else if wasCancelled {
            status = .cancelled
        } else if connectionLost || (!errors.isEmpty && filesCopied + filesSkipped == 0) {
            // Nothing could be read, or the server went away before the end.
            status = .failed
        } else if !errors.isEmpty {
            status = .completedWithErrors
        } else {
            status = .completed
        }

        let manifest = AFPBackupSnapshotManifest(
            id: snapshotID,
            jobID: config.id,
            jobName: config.name,
            serverName: effectiveServerName,
            volumeName: resolvedVolumeName,
            remoteSubpath: normalizedSubpath,
            contentSubdirectory: contentSubdir,
            snapshotPath: dryRun ? destPath : finalSnapshotURL.path,
            previousSnapshotID: previousManifest?.id,
            startedAt: now,
            completedAt: completedAt,
            durationSeconds: max(0, completedAt.timeIntervalSince(now)),
            status: status,
            filesCopied: filesCopied,
            filesSkipped: filesSkipped,
            directoriesCreated: directoriesCreated,
            bytesTransferred: bytesTransferred,
            totalLogicalBytes: totalLogicalBytes,
            errors: errors,
            entries: entries,
            source: config.source
        )

        if !dryRun {
            let maxKeep = config.maxSnapshotsToKeep
            let didCancel = wasCancelled
            try await AFPBackupDiskIO.run {
                let fm = FileManager.default
                if didCancel {
                    // Clean up partial staging directory on cancellation so we never leave half-baked snapshots.
                    try? fm.removeItem(at: stagingDirURL)
                    return
                }

                let manifestData = try Self.makeJSONEncoder().encode(manifest)
                let stagingManifestURL = stagingDirURL.appendingPathComponent(AFPBackupSnapshotManifest.manifestFilename)
                try manifestData.writeAtomicallyIfSupported(to: stagingManifestURL)

                // Atomically commit staging directory -> final timestamped snapshot directory.
                try fm.moveItem(at: stagingDirURL, to: finalSnapshotURL)

                // Update `.latest-snapshot` pointer & best-effort `latest` symlink for usable snapshots.
                if status.isUsableAsBaseline {
                    let destURL = URL(fileURLWithPath: destPath, isDirectory: true)
                    let pointerURL = destURL.appendingPathComponent(AFPBackupSnapshotManifest.latestPointerFilename)
                    try Data((snapshotID + "\n").utf8).writeAtomicallyIfSupported(to: pointerURL)

                    let latestLinkURL = destURL.appendingPathComponent("latest")
                    try? fm.removeItem(at: latestLinkURL)
                    try? fm.createSymbolicLink(atPath: latestLinkURL.path, withDestinationPath: snapshotID)

                    if let maxKeep, maxKeep > 0 {
                        Self.pruneOldSnapshotsSync(in: destPath, keep: maxKeep, newest: manifest)
                    }
                }
                Self.removeSupersededFailedSnapshotsSync(in: destPath, newest: manifest)
            }
        }

        return manifest
    }

    // MARK: - Single File Copy Helper

    private enum CopyOutcome: Sendable {
        case copied(Int64)
        case cancelled
        case failed(String)
    }

    private static func copySingleFile(
        transferService: FileTransferService,
        connectionID: ConnectionIdentity,
        volumeID: UInt16,
        entry: FileEntry,
        destinationURL: URL,
        jobID: String,
        jobName: String,
        baseBytesTransferred: Int64,
        totalBytesToTransfer: Int64,
        filesScanned: Int,
        filesProcessed: Int,
        totalFiles: Int,
        filesCopied: Int,
        filesSkipped: Int,
        relativePath: String,
        progress: (@Sendable (AFPBackupProgress) -> Void)?
    ) async -> CopyOutcome {
        let remoteRef = RemoteItemReference(
            connection: connectionID,
            volumeID: volumeID,
            parentDirectoryID: entry.parentDirectoryID,
            nodeID: entry.nodeID == 0 ? nil : entry.nodeID,
            name: entry.fileName,
            isDirectory: false
        )
        let request = TransferRequest(
            direction: .download(remote: remoteRef, localDestination: destinationURL),
            collisionPolicy: .replace,
            metadata: .all,
            expectedByteCount: entry.totalSize
        )

        let outcome = await transferService.download(request) { transferProgress in
            progress?(AFPBackupProgress(
                jobID: jobID,
                jobName: jobName,
                phase: .backingUp,
                filesScanned: filesScanned,
                filesProcessed: filesProcessed,
                totalFiles: totalFiles,
                filesCopied: filesCopied,
                filesSkipped: filesSkipped,
                bytesTransferred: baseBytesTransferred.saturatingAdd(transferProgress.bytesTransferred),
                totalBytesToTransfer: totalBytesToTransfer,
                currentFile: relativePath
            ))
        }

        switch outcome {
        case .succeeded(let dataBytes):
            // Ensure creationDate is preserved even if `getFileDirParams` omitted it
            // while `FPEnumerate` provided it.
            let totalMoved = dataBytes.saturatingAdd(entry.rsrcSize)
            return .copied(totalMoved)
        case .cancelled:
            return .cancelled
        case .failed(let msg):
            return .failed(msg)
        case .partial(let results):
            let errText = results.compactMap { item -> String? in
                if case .failed(let msg) = item.outcome { return msg }
                return nil
            }.joined(separator: "; ")
            return .failed(errText.isEmpty ? "Partial transfer failure" : errText)
        case .uncertain(_, let detail):
            return .failed(detail)
        }
    }

    // MARK: - Hard-Link + AppleDouble Sidecar Helpers

    /// Hard-links an unchanged file from the previous snapshot into the new snapshot.
    ///
    /// On macOS (APFS/HFS+), hard links share the inode and therefore automatically
    /// preserve `com.apple.ResourceFork`, `com.apple.FinderInfo`, creation date, and
    /// modification date with zero extra disk usage. On Linux/non-Darwin hosts, the
    /// companion `._filename` AppleDouble sidecar is also hard-linked alongside the
    /// data file. Falls back cleanly to copying if the filesystem forbids hard links.
    static func linkOrCopyWithSidecar(from sourceURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        let parentDir = destinationURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        do {
            try fm.linkItem(at: sourceURL, to: destinationURL)
        } catch {
            try fm.copyItem(at: sourceURL, to: destinationURL)
        }

        // Preserve companion AppleDouble sidecar (`._filename`) if present.
        let srcSidecar = MetadataWriter.appleDoubleURL(for: sourceURL)
        if fm.fileExists(atPath: srcSidecar.path) {
            let dstSidecar = MetadataWriter.appleDoubleURL(for: destinationURL)
            if fm.fileExists(atPath: dstSidecar.path) {
                try? fm.removeItem(at: dstSidecar)
            }
            do {
                try fm.linkItem(at: srcSidecar, to: dstSidecar)
            } catch {
                try fm.copyItem(at: srcSidecar, to: dstSidecar)
            }
        }
    }

    // MARK: - Retention Pruning

    /// Removes this job's snapshots beyond the newest `keep`. Other jobs' snapshots stay, and a
    /// run with errors never removes a snapshot without errors.
    static func pruneOldSnapshotsSync(
        in destinationPath: String,
        keep: Int,
        newest: AFPBackupSnapshotManifest
    ) {
        guard keep > 0 else { return }
        let fm = FileManager.default
        let manifests = listSnapshotsSync(in: destinationPath)
            .filter { $0.jobID == newest.jobID && $0.status.isUsableAsBaseline }

        for stale in manifests.dropFirst(keep) where stale.id != newest.id {
            if stale.status == .completed && newest.status != .completed { continue }
            try? fm.removeItem(atPath: stale.snapshotPath)
        }
    }

    /// Removes this job's earlier broken-off snapshots. The newest one contains their files.
    static func removeSupersededFailedSnapshotsSync(
        in destinationPath: String,
        newest: AFPBackupSnapshotManifest
    ) {
        for stale in listSnapshotsSync(in: destinationPath)
        where stale.jobID == newest.jobID && stale.status == .failed && stale.id != newest.id {
            try? FileManager.default.removeItem(atPath: stale.snapshotPath)
        }
    }

    /// Removes staging folders that a crash left behind. Only folders older than a week go,
    /// because another process may be writing a newer one right now.
    static func removeAbandonedStagingDirectoriesSync(in destinationPath: String, now: Date) {
        let prefix = ".in-progress-"
        let cutoff = formatSnapshotTimestampUTC(now.addingTimeInterval(-7 * 86_400))
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: destinationPath)) ?? [] where name.hasPrefix(prefix) {
            // The rest of the name is a snapshot ID, which sorts by date.
            let id = name.dropFirst(prefix.count)
            guard id.first?.isNumber == true, id.prefix(cutoff.count) < cutoff[...] else { continue }
            try? fm.removeItem(atPath: destinationPath + "/" + name)
        }
    }

    // MARK: - Path & Snapshot ID Helpers

    static func normalizeRemoteSubpath(_ raw: String) -> String {
        let trimmed = raw.afpTrimmedASCII()
        if trimmed.isEmpty || trimmed == "/" {
            return "/"
        }
        return trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
    }

    /// Convert a single Classic Mac AFP filename or folder component into a safe local POSIX
    /// filename component without splitting on embedded forward slashes (`/`).
    ///
    /// Per *Inside AppleTalk, Second Edition* (1990), Chapter 13 (pp. 13-14–13-16), Classic Mac
    /// HFS/AFP uses `:` as the path separator and allows `/` freely inside individual filenames
    /// (for example, Mac OS 9 Installer's `"Log File (12/26/26 12.42 PM)"`). Passing a single
    /// component into `AFPPath(raw)` would split on `/` and discard everything before the last
    /// slash; constructing `AFPPath(components: [raw])` preserves the entire component via the
    /// canonical HFS↔POSIX `/`↔`:` translation.
    static func sanitizeLocalComponent(_ raw: String, fallback: String) -> String {
        let afpLocal = AFPPath(components: [raw]).localName
        let cleaned = ClassicMacPath.sanitizeFilename(afpLocal)
        var out = ""
        out.reserveCapacity(cleaned.count)
        for ch in cleaned {
            if ch == "/" || ch == "\\" || ch == "\0" {
                out.append("_")
            } else {
                out.append(ch)
            }
        }
        let trimmed = out.afpTrimmedASCII()
        if trimmed.isEmpty || trimmed == "." || trimmed == ".." || trimmed == AFPBackupSnapshotManifest.manifestFilename {
            return fallback
        }
        return trimmed
    }

    /// Assigns each remote file and folder its own local path.
    ///
    /// Every component is sanitized, so no path can leave the snapshot. Two remote names that
    /// become the same local name ("Read Me" and "Read Me "), or that differ only in case, get
    /// different local names, because one would otherwise overwrite the other.
    ///
    /// The same goes for `._<name>`: that is where a disk without extended attributes keeps the resource fork and
    /// Finder info of `<name>` (AppleDouble), and Mac volumes hold real files with such names. A Linux host always
    /// writes them there, and macOS does it on FAT, exFAT and many network disks.
    struct LocalPathPlan: Sendable {
        private var directories: [[String]: String] = [[]: ""]
        private var taken: Set<String> = []
        /// The local paths of all folders below the root, parents first.
        private(set) var directoryPaths: [String] = []

        /// - Parameter directories: Remote folders as component lists, parents first.
        init(directories remote: [[String]]) {
            for components in remote where !components.isEmpty && directories[components] == nil {
                let path = claim(components[components.count - 1], in: Array(components.dropLast()), fallback: "_dir")
                directories[components] = path
                directoryPaths.append(path)
            }
        }

        mutating func addFile(_ name: String, in directory: [String]) -> String {
            claim(name, in: directory, fallback: "_file")
        }

        private mutating func claim(_ name: String, in directory: [String], fallback: String) -> String {
            let parent = directories[directory] ?? ""
            let prefix = parent.isEmpty ? "" : parent + "/"
            let base = AFPBackupEngine.sanitizeLocalComponent(name, fallback: fallback)
            var candidate = base
            var number = 2
            while true {
                let own = Self.key(prefix + candidate)
                let sidecar = Self.key(prefix + "._" + candidate)
                if !taken.contains(own), !taken.contains(sidecar) {
                    taken.insert(own)
                    taken.insert(sidecar)
                    return prefix + candidate
                }
                candidate = "\(base) (\(number))"
                number += 1
            }
        }

        private static func key(_ path: String) -> String {
            path.precomposedStringWithCanonicalMapping.lowercased()
        }
    }

    /// Chooses a snapshot ID and claims it by creating its staging folder. Another process may back up to the same
    /// place in the same second, and only one of them can create the folder.
    static func reserveSnapshotID(from date: Date, destination: String) throws -> String {
        while true {
            let id = makeSnapshotID(from: date, existingDestination: destination)
            let staging = destination + "/.in-progress-" + id
            do {
                try FileManager.default.createDirectory(atPath: staging, withIntermediateDirectories: false)
                return id
            } catch {
                // Taken in the meantime: the next ID differs. Anything else is a real error.
                guard FileManager.default.fileExists(atPath: staging) else { throw error }
            }
        }
    }

    /// Formats a local-timezone-independent UTC timestamp ID (`YYYY-MM-DD_HHMMSS`),
    /// adding a numeric suffix if another snapshot with the same second already exists.
    static func makeSnapshotID(from date: Date, existingDestination: String) -> String {
        let base = formatSnapshotTimestampUTC(date)
        let fm = FileManager.default
        let destURL = URL(fileURLWithPath: existingDestination, isDirectory: true)

        var candidate = base
        var suffix = 1
        while fm.fileExists(atPath: destURL.appendingPathComponent(candidate).path)
            || fm.fileExists(atPath: destURL.appendingPathComponent(".in-progress-\(candidate)").path) {
            candidate = "\(base)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    /// Pure-Swift UTC formatter (`YYYY-MM-DD_HHMMSS`) avoiding `DateFormatter` overhead / locale quirks.
    static func formatSnapshotTimestampUTC(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        let hh = comps.hour ?? 0
        let mm = comps.minute ?? 0
        let ss = comps.second ?? 0
        func pad2(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
        func pad4(_ n: Int) -> String {
            if n < 10 { return "000\(n)" }
            if n < 100 { return "00\(n)" }
            if n < 1000 { return "0\(n)" }
            return "\(n)"
        }
        return "\(pad4(y))-\(pad2(m))-\(pad2(d))_\(pad2(hh))\(pad2(mm))\(pad2(ss))"
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = afpTrimmedASCII()
        return trimmed.isEmpty ? nil : trimmed
    }
}
