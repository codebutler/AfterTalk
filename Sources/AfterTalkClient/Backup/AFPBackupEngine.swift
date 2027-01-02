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

/// Copies the files that have changed on a server volume into a new local snapshot.
///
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

    /// Lists the valid snapshot manifests stored inside `destinationPath`, newest first. Their `entries` are empty:
    /// a volume has many thousand files, and the records of all snapshots together would fill the memory.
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
                  var manifest = try? decoder.decode(AFPBackupSnapshotManifest.Summary.self, from: data).manifest else {
                continue
            }
            manifest.snapshotPath = child.path
            manifests.append(manifest)
        }

        return newestFirst(manifests, now: Date())
    }

    /// Sorts snapshots. Those from the future come last: they were made before the clock was set back.
    static func newestFirst(_ snapshots: [AFPBackupSnapshotManifest], now: Date) -> [AFPBackupSnapshotManifest] {
        let latest = now.addingTimeInterval(AFPBackupJobConfig.clockTolerance)
        return snapshots.sorted { lhs, rhs in
            let isFuture = (lhs.completedAt > latest, rhs.completedAt > latest)
            if isFuture.0 != isFuture.1 { return isFuture.1 }
            if lhs.completedAt != rhs.completedAt { return lhs.completedAt > rhs.completedAt }
            return lhs.id > rhs.id
        }
    }

    /// Reads the file records that ``listSnapshotsSync(in:)`` leaves out. A manifest that can't be read any more has none.
    static func withEntriesSync(_ listed: AFPBackupSnapshotManifest) -> AFPBackupSnapshotManifest {
        let url = URL(fileURLWithPath: listed.snapshotPath, isDirectory: true)
            .appendingPathComponent(AFPBackupSnapshotManifest.manifestFilename)
        guard let data = try? Data(contentsOf: url),
              var manifest = try? makeJSONDecoder().decode(AFPBackupSnapshotManifest.self, from: data) else {
            return listed
        }
        manifest.snapshotPath = listed.snapshotPath
        return manifest
    }

    /// What a snapshot is a copy of. Files are only reused between snapshots of the same source.
    struct SnapshotSource: Equatable {
        let serverName: String
        let volumeName: String
        let remoteSubpath: String
        /// Two servers can have the same name. So the snapshot must be from the same job, whose server can have got
        /// another address, or from the same address.
        let jobID: String
        let address: AFPBackupSource?

        init(serverName: String, volumeName: String, remoteSubpath: String, jobID: String, address: AFPBackupSource?) {
            self.jobID = jobID
            self.address = address
            self.serverName = serverName
            self.volumeName = volumeName
            self.remoteSubpath = remoteSubpath
        }

        init(of manifest: AFPBackupSnapshotManifest) {
            self.init(
                serverName: manifest.serverName, volumeName: manifest.volumeName, remoteSubpath: manifest.remoteSubpath,
                jobID: manifest.jobID, address: manifest.source
            )
        }

        func matches(_ manifest: AFPBackupSnapshotManifest) -> Bool {
            manifest.serverName == serverName
                && manifest.volumeName == volumeName
                && manifest.remoteSubpath == remoteSubpath
                && (manifest.jobID == jobID || manifest.source != nil && manifest.source == address)
        }
    }

    /// The snapshots whose files the next run may reuse, oldest first: the latest usable one of
    /// this source, and a later run that broke off, if there is one. These have their file records.
    static func findReusableSnapshotsSync(
        in destinationPath: String,
        source: SnapshotSource
    ) -> [AFPBackupSnapshotManifest] {
        let snapshots = listSnapshotsSync(in: destinationPath).filter { source.matches($0) }
        guard let baseline = snapshots.firstIndex(where: { $0.status.isUsableAsBaseline }) else {
            return snapshots.first(where: { $0.status == .failed }).map { [withEntriesSync($0)] } ?? []
        }
        // Each run removes the earlier broken-off ones of its job, so one from the future is still the last one.
        let latest = Date().addingTimeInterval(AFPBackupJobConfig.clockTolerance)
        let interrupted = snapshots[..<baseline].first(where: { $0.status == .failed })
            ?? snapshots.first(where: {
                $0.status == .failed && $0.completedAt > latest && $0.jobID == source.jobID
            })
        return ([snapshots[baseline]] + (interrupted.map { [$0] } ?? [])).map(withEntriesSync)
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
        let destPath = config.destinationPath.trimmingASCIIWhitespace()
        guard !destPath.isEmpty else {
            throw AFPBackupError.invalidConfiguration("Destination path cannot be empty.")
        }

        // 1. Resolve & open target AFP volume.
        let serverName = await session.serverName
        let resolvedVolumeName: String
        if !config.volumeName.trimmingASCIIWhitespace().isEmpty {
            resolvedVolumeName = config.volumeName.trimmingASCIIWhitespace()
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
            remoteSubpath: normalizedSubpath,
            jobID: config.id,
            address: config.source
        )
        let heldBackups = config.lastUsedDestination == config.destinationPath
        let reusableSnapshots: [AFPBackupSnapshotManifest] = try await AFPBackupDiskIO.run {
            // Creating the folder again would put a full copy on the system disk while the backup disk is not
            // connected. A mount point is an empty folder then.
            if heldBackups, (try? FileManager.default.contentsOfDirectory(atPath: destPath))?.isEmpty ?? true {
                throw AFPBackupError.destinationUnavailable(
                    "The folder '\(destPath)', which had the earlier backups, is missing or empty. "
                        + "Connect its disk, or choose another folder."
                )
            }
            if !dryRun {
                try FileManager.default.createDirectory(
                    atPath: destPath,
                    withIntermediateDirectories: true
                )
                Self.removeAbandonedStagingDirectoriesSync(in: destPath, now: now)
            }
            return Self.findReusableSnapshotsSync(in: destPath, source: source)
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
        let folders = AFPBackupSnapshotFolders(id: snapshotID, destination: destPath, contentSubdirectory: contentSubdir)

        do {
            let scan = try await DirectoryScanner.scan(
                session: session,
                remotePath: normalizedSubpath,
                localBasePath: folders.content.path,
                skipSystemFolders: !config.includeSystemFolders,
                progress: ClosureScanProgressHandler { update in
                    progress?(AFPBackupProgress(
                        jobID: config.id,
                        jobName: config.name,
                        phase: .scanning,
                        filesScanned: update.fileCount
                    ))
                }
            )

            // 4. Plan which files to copy, and which to hard-link because they have not changed.
            let plan = try await AFPBackupDiskIO.run {
                AFPBackupPlan(scan: scan, reusing: reusableSnapshots, content: folders.content)
            }

            // 5. Bring every file into the staging folder.
            var run = await AFPBackupRun(
                plan: plan, folders: folders, config: config, dryRun: dryRun,
                session: session, volumeID: volumeID, report: progress
            )
            let directoriesCreated = dryRun ? 0 : try await run.createFolders()
            await run.processFiles()

            // 6. Finalize snapshot atomically & persist manifest.json.
            let completedAt = Date()
            let manifest = AFPBackupSnapshotManifest(
                id: snapshotID,
                jobID: config.id,
                jobName: config.name,
                serverName: effectiveServerName,
                volumeName: resolvedVolumeName,
                remoteSubpath: normalizedSubpath,
                contentSubdirectory: contentSubdir,
                snapshotPath: dryRun ? destPath : folders.final.path,
                previousSnapshotID: reusableSnapshots.last?.id,
                startedAt: now,
                completedAt: completedAt,
                durationSeconds: max(0, completedAt.timeIntervalSince(now)),
                status: run.status,
                filesCopied: run.filesCopied,
                filesSkipped: run.filesSkipped,
                directoriesCreated: directoriesCreated,
                bytesTransferred: run.bytesTransferred,
                totalLogicalBytes: run.totalLogicalBytes,
                errors: run.errors,
                entries: run.entries,
                source: config.source
            )
            if !dryRun {
                let maxKeep = config.maxSnapshotsToKeep
                try await AFPBackupDiskIO.run { try finishSnapshotSync(manifest, in: folders, maxKeep: maxKeep) }
            }
            return manifest
        } catch {
            // Half a copy is of no use, and every retry would add another one to a disk that may be full.
            if !dryRun {
                try? await AFPBackupDiskIO.run { try FileManager.default.removeItem(at: folders.staging) }
            }
            throw error
        }
    }

    /// Writes the manifest and gives the snapshot its final name, or removes a cancelled one. Then points
    /// `.latest-snapshot` and `latest` to it and removes the snapshots that it makes unnecessary.
    private static func finishSnapshotSync(
        _ manifest: AFPBackupSnapshotManifest,
        in folders: AFPBackupSnapshotFolders,
        maxKeep: Int?
    ) throws {
        let fm = FileManager.default
        if manifest.status == .cancelled {
            // Clean up partial staging directory on cancellation so we never leave half-baked snapshots.
            try? fm.removeItem(at: folders.staging)
            return
        }

        let manifestData = try makeJSONEncoder().encode(manifest)
        let stagingManifestURL = folders.staging.appendingPathComponent(AFPBackupSnapshotManifest.manifestFilename)
        try manifestData.writeAtomicallyIfSupported(to: stagingManifestURL)

        // Atomically commit staging directory -> final timestamped snapshot directory.
        try fm.moveItem(at: folders.staging, to: folders.final)

        // Update `.latest-snapshot` pointer & best-effort `latest` symlink for usable snapshots.
        if manifest.status.isUsableAsBaseline {
            let destURL = URL(fileURLWithPath: folders.destination, isDirectory: true)
            let pointerURL = destURL.appendingPathComponent(AFPBackupSnapshotManifest.latestPointerFilename)
            try Data((manifest.id + "\n").utf8).writeAtomicallyIfSupported(to: pointerURL)

            pointLatestLinkSync(in: folders.destination, to: manifest.id)
        }
        let snapshots = listSnapshotsSync(in: folders.destination)
        if manifest.status.isUsableAsBaseline, let maxKeep {
            pruneOldSnapshotsSync(snapshots, keep: maxKeep, newest: manifest)
        }
        removeSupersededFailedSnapshotsSync(snapshots, newest: manifest)
    }

    /// Points the `latest` link to a snapshot. The destination can be any folder of the user, so a file or folder
    /// named `latest`, or a link that leads somewhere else, is not ours and stays. Then there is no link.
    static func pointLatestLinkSync(in destinationPath: String, to snapshotID: String) {
        let fm = FileManager.default
        let link = URL(fileURLWithPath: destinationPath, isDirectory: true).appendingPathComponent("latest").path
        // Fails for everything but a symbolic link.
        if let target = try? fm.destinationOfSymbolicLink(atPath: link) {
            guard isSnapshotID(target) else { return }
            try? fm.removeItem(atPath: link)
        }
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: snapshotID)
    }

    /// Whether a name has the form that ``makeSnapshotID(from:existingDestination:)`` gives, such as
    /// `2026-12-28_223508` or `2026-12-28_223508-1`.
    static func isSnapshotID(_ name: String) -> Bool {
        let form = Array("0000-00-00_000000".utf8)
        let bytes = Array(name.utf8)
        func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }
        guard bytes.count >= form.count,
              zip(bytes, form).allSatisfy({ isDigit($1) ? isDigit($0) : $0 == $1 }) else { return false }
        let suffix = bytes.dropFirst(form.count)
        return suffix.isEmpty || (suffix.first == UInt8(ascii: "-") && suffix.count > 1 && suffix.dropFirst().allSatisfy(isDigit))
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
    /// run with errors never removes a snapshot without errors. Nor do runs that found nearly nothing remove the last
    /// snapshot with the files: the disk may have been erased, or another computer may have answered. `snapshots` are those of the destination, newest first.
    static func pruneOldSnapshotsSync(
        _ snapshots: [AFPBackupSnapshotManifest],
        keep: Int,
        newest: AFPBackupSnapshotManifest
    ) {
        guard keep > 0 else { return }
        let fm = FileManager.default
        let manifests = snapshots
            .filter { $0.jobID == newest.jobID && $0.status.isUsableAsBaseline }

        func fileCount(_ manifest: AFPBackupSnapshotManifest) -> Int {
            manifest.filesCopied.saturatingAdd(manifest.filesSkipped)
        }
        let most = manifests.prefix(keep).map(fileCount).max() ?? 0
        // `manifests` has the newest first, and `max` returns the first of equals.
        let lastFull = manifests.dropFirst(keep)
            .filter { fileCount($0) > 0 && (fileCount($0) - 1) / 10 >= most }
            .max { fileCount($0) < fileCount($1) }
        for stale in manifests.dropFirst(keep) where stale.id != newest.id && stale.id != lastFull?.id {
            if stale.status == .completed && newest.status != .completed { continue }
            try? fm.removeItem(atPath: stale.snapshotPath)
        }
    }

    /// Removes this job's earlier broken-off snapshots of the same source. The newest one contains their files.
    /// A job can have been pointed at another disk since, and then they may be the only copy of the earlier one.
    static func removeSupersededFailedSnapshotsSync(
        _ snapshots: [AFPBackupSnapshotManifest],
        newest: AFPBackupSnapshotManifest
    ) {
        let source = SnapshotSource(of: newest)
        for stale in snapshots
        where stale.jobID == newest.jobID && stale.status == .failed && stale.id != newest.id && source.matches(stale) {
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
        let trimmed = raw.trimmingASCIIWhitespace()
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
        let out = cleaned.replacingScalars { $0 == "/" || $0 == "\\" || $0 == "\0" ? "_" : $0 }
        let trimmed = out.trimmingASCIIWhitespace()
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
        /// The first number that was not tried yet for a path that was taken. A hostile server can list many
        /// thousand files of one name, and trying all numbers again for each would take hours.
        private var nextNumber: [String: Int] = [:]
        /// The local paths of all folders below the root, parents first.
        private(set) var directoryPaths: [String] = []
        /// The names and local path of each remote folder, by remote path. Filled when it is needed. Names can contain
        /// "/", so one path can stand for several folders.
        private var remoteFolders: [String: [(names: [String], path: String)]] = [:]
        /// The local folders that ``keepFile(_:earlierPath:)`` made, by the path they would have without a collision.
        private var keptFolders: [String: String] = [:]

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

        /// A free path for a file of an earlier snapshot whose folder could not be listed this time. It goes to where
        /// that folder is now, and never takes the place of another file.
        ///
        /// - Parameter earlierPath: Its local path in the earlier snapshot.
        mutating func keepFile(_ remotePath: String, earlierPath: String) -> String {
            if remoteFolders.isEmpty {
                for (components, path) in directories {
                    remoteFolders[components.joined(separator: "/"), default: []].append((components, path))
                }
            }
            var names = earlierPath.splitScalars(separator: "/").map { String($0) }
            guard let file = names.popLast() else { return "_file" }
            /// Whether a folder can have had the first local names of the file. A second one of a name got a number.
            func isOnTheWay(_ folder: [String]) -> Bool {
                folder.count <= names.count && zip(folder, names).allSatisfy { remote, local in
                    let name = AFPBackupEngine.sanitizeLocalComponent(remote, fallback: "_dir")
                    return local == name || local.hasPrefix(name + " (")
                }
            }
            // The deepest folder on the way to the file that this run knows.
            var rest = remotePath.utf8[...]
            var known = (depth: 0, path: "")
            while let slash = rest.lastIndex(of: UInt8(ascii: "/")) {
                rest = rest[..<slash]
                if let folder = remoteFolders[String(Substring(rest))]?.first(where: { isOnTheWay($0.names) }) {
                    known = (folder.names.count, folder.path)
                    break
                }
            }
            var parent = known.path
            for name in names.dropFirst(known.depth) {
                let earlier = parent + "/" + name
                let path = keptFolders[earlier] ?? claim(base: name, in: parent)
                keptFolders[earlier] = path
                parent = path
            }
            return claim(base: file, in: parent)
        }

        private mutating func claim(_ name: String, in directory: [String], fallback: String) -> String {
            claim(
                base: AFPBackupEngine.sanitizeLocalComponent(name, fallback: fallback), in: directories[directory] ?? "")
        }

        private mutating func claim(base: String, in parent: String) -> String {
            let prefix = parent.isEmpty ? "" : parent + "/"
            let baseKey = Self.key(prefix + base)
            var candidate = base
            var number = nextNumber[baseKey] ?? 1
            while true {
                if number > 1 { candidate = "\(base) (\(number))" }
                number += 1
                let own = Self.key(prefix + candidate)
                let sidecar = Self.key(prefix + "._" + candidate)
                if !taken.contains(own), !taken.contains(sidecar) {
                    taken.insert(own)
                    taken.insert(sidecar)
                    if number > 2 { nextNumber[baseKey] = number }
                    return prefix + candidate
                }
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
