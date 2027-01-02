// AFPBackupRun.swift
// AfterTalkClient
//
// One backup run: plan the files, bring each into the new snapshot, record what happened, finish.

import AFPProtocol
import AFPSession
import Foundation
import Logging
import Shared
import ClassicMacFormats
import Utilities

/// Where a run writes its snapshot.
struct AFPBackupSnapshotFolders: Sendable {
    let id: String
    /// The backup target's folder, which holds all snapshots.
    let destination: String
    /// The run's own folder until it is finished.
    let staging: URL
    /// The folder's name once it is finished.
    let final: URL
    /// The folder in `staging` that stands for the volume.
    let content: URL

    init(id: String, destination: String, contentSubdirectory: String) {
        self.id = id
        self.destination = destination
        let parent = URL(fileURLWithPath: destination, isDirectory: true)
        staging = parent.appendingPathComponent(".in-progress-\(id)", isDirectory: true)
        final = parent.appendingPathComponent(id, isDirectory: true)
        content = staging.appendingPathComponent(contentSubdirectory, isDirectory: true)
    }
}

/// What a run is going to do, decided before it copies anything.
struct AFPBackupPlan: Sendable {
    /// A file in an earlier snapshot.
    struct PreviousCopy: Sendable {
        let record: AFPBackupFileRecord
        let url: URL

        /// Others may be able to write to the disk with the backups, and the path comes from the manifest there. Only a
        /// file that is really inside its snapshot may be taken into the next one.
        init?(_ record: AFPBackupFileRecord, in snapshot: AFPBackupSnapshotManifest) {
            let names = [snapshot.contentSubdirectory] + record.relativePath.splitScalars(separator: "/", omittingEmptySubsequences: false)
            guard !names.contains(where: { ["", ".", ".."].contains($0) || $0.utf8.contains { $0 == 0 || $0 == 0x2F } })
            else { return nil }
            self.record = record
            url = URL(fileURLWithPath: snapshot.snapshotPath, isDirectory: true)
                .appendingPathComponent(names.joined(separator: "/"), isDirectory: false)
            snapshotPath = snapshot.snapshotPath
        }

        private let snapshotPath: String

        /// Whether the file exists, and neither it nor a folder on the way to it is a link. Looks at the local disk.
        func exists(knownFolders: inout [String: Bool]) -> Bool {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes?[.type] as? FileAttributeType == .typeRegular else { return false }
            let folder = url.deletingLastPathComponent()
            if let known = knownFolders[folder.path] { return known }
            let root = URL(fileURLWithPath: snapshotPath, isDirectory: true).resolvingSymlinksInPath().path
            let below = folder.path.dropFirst(snapshotPath.count)
            let isInside = folder.resolvingSymlinksInPath().path == root + below
            knownFolders[folder.path] = isInside
            return isInside
        }
    }

    /// A file on the server and its place in the new snapshot.
    struct Item: Sendable {
        let entry: FileEntry
        /// The record of the file as the server describes it. `action` and `bytesTransferred` are filled in when
        /// the file has been dealt with.
        let record: AFPBackupFileRecord
        let localURL: URL
        /// The earlier copy, if the file has not changed since.
        let unchangedCopy: URL?

        var relativePath: String { record.relativePath }
    }

    let items: [Item]
    /// The folders to create below the content folder, parents first.
    let directoryPaths: [String]
    /// Remote folders that could not be listed.
    let skippedDirectories: [String]
    let filesScanned: Int
    let bytesToTransfer: Int64
    /// The files of the earlier snapshots by remote path. Where two snapshots have a file, the later one counts.
    let previousCopies: [String: PreviousCopy]
    /// The files of the earlier snapshots in folders that could not be listed, and their places in the new snapshot.
    let unseenCopies: [(remotePath: String, relativePath: String)]

    /// Compares what the server has with the earlier snapshots. Looks at the local disk, so it must not run on
    /// Swift's cooperative threads.
    ///
    /// - Parameter snapshots: The snapshots whose files may be reused, oldest first.
    init(scan: DirectoryScan, reusing snapshots: [AFPBackupSnapshotManifest], content: URL) {
        var previousCopies: [String: PreviousCopy] = [:]
        for snapshot in snapshots {
            for record in snapshot.entries where record.action == .copied || record.action == .linked {
                if let copy = PreviousCopy(record, in: snapshot) { previousCopies[record.remotePath] = copy }
            }
        }

        var localPaths = AFPBackupEngine.LocalPathPlan(directories: scan.directoryComponents)
        directoryPaths = localPaths.directoryPaths
        var knownFolders: [String: Bool] = [:]
        items = scan.files.map { entry in
            let relativePath = localPaths.addFile(entry.fileName, in: entry.dirPath)
            let record = AFPBackupFileRecord(entry, relativePath: relativePath)
            let previous = previousCopies[entry.relativePath].flatMap { previous in
                previous.record.matchesRemote(
                    dataForkLength: record.dataForkLength,
                    resourceForkLength: record.resourceForkLength,
                    modificationTimestamp: record.modificationTimestamp,
                    finderInfoHex: record.finderInfoHex
                ) && previous.exists(knownFolders: &knownFolders) ? previous.url : nil
            }
            return Item(
                entry: entry, record: record,
                localURL: content.appendingPathComponent(relativePath, isDirectory: false), unchangedCopy: previous
            )
        }
        bytesToTransfer = items.reduce(0) { $1.unchangedCopy == nil ? $0.saturatingAdd($1.entry.totalSize) : $0 }
        skippedDirectories = scan.skippedDirs
        var unseen: [(remotePath: String, relativePath: String)] = []
        if !scan.skippedDirs.isEmpty {
            let planned = Set(items.map(\.entry.relativePath))
            let skipped = Set(scan.skippedDirs)
            for (remotePath, previous) in previousCopies.sorted(by: { $0.key < $1.key })
            where !planned.contains(remotePath) && Self.isBelow(skipped, remotePath) {
                unseen.append((
                    remotePath, localPaths.keepFile(remotePath, earlierPath: previous.record.relativePath)))
            }
        }
        unseenCopies = unseen
        filesScanned = scan.files.count
        self.previousCopies = previousCopies
    }

    /// Whether a path leads through one of `folders`. Looks up each folder on the way, because there can be very many.
    static func isBelow(_ folders: Set<String>, _ path: String) -> Bool {
        var rest = path.utf8[...]
        while let slash = rest.lastIndex(of: UInt8(ascii: "/")) {
            rest = rest[..<slash]
            if folders.contains(String(Substring(rest))) { return true }
        }
        return false
    }
}

/// Brings the files of a plan into the snapshot and keeps the account.
struct AFPBackupRun {
    /// What happened to one file.
    private enum Outcome {
        /// The earlier copy was linked into the new snapshot.
        case linked
        case copied(Int64)
        /// Dry run: the file would be copied.
        case wouldCopy
        case cancelled
        case failed(String)
    }

    private static let logger = Logger(label: "com.codebutler.aftertalk.backup.engine")

    let plan: AFPBackupPlan
    let folders: AFPBackupSnapshotFolders
    let config: AFPBackupJobConfig
    let dryRun: Bool
    let session: AFPSession
    let volumeID: UInt16
    let report: (@Sendable (AFPBackupProgress) -> Void)?

    private let transferService: FileTransferService
    private let connectionID = ConnectionIdentity(applicationID: UUID(), generation: 1)

    private(set) var entries: [AFPBackupFileRecord] = []
    private(set) var errors: [AFPBackupFileError]
    private(set) var filesCopied = 0
    private(set) var filesSkipped = 0
    private(set) var bytesTransferred: Int64 = 0
    private(set) var totalLogicalBytes: Int64 = 0
    private(set) var wasCancelled = false
    private(set) var connectionLost = false

    init(
        plan: AFPBackupPlan, folders: AFPBackupSnapshotFolders, config: AFPBackupJobConfig, dryRun: Bool,
        session: AFPSession, volumeID: UInt16, report: (@Sendable (AFPBackupProgress) -> Void)?
    ) async {
        self.plan = plan
        self.folders = folders
        self.config = config
        self.dryRun = dryRun
        self.session = session
        self.volumeID = volumeID
        self.report = report
        transferService = FileTransferService(client: await session.afpClient)
        entries.reserveCapacity(plan.items.count)
        errors = plan.skippedDirectories.map {
            AFPBackupFileError(relativePath: $0, message: "Directory could not be enumerated")
        }
    }

    var status: AFPBackupSnapshotStatus {
        if dryRun { return .dryRun }
        if wasCancelled { return .cancelled }
        // Nothing could be read, or the server went away before the end.
        if connectionLost || (!errors.isEmpty && filesCopied + filesSkipped == 0) { return .failed }
        return errors.isEmpty ? .completed : .completedWithErrors
    }

    // MARK: - Steps

    /// Creates the snapshot's folders and returns how many.
    func createFolders() async throws -> Int {
        let content = folders.content
        let directories = plan.directoryPaths.map { content.appendingPathComponent($0, isDirectory: true) }
        return try await AFPBackupDiskIO.run {
            let fm = FileManager.default
            try fm.createDirectory(at: content, withIntermediateDirectories: true)
            var count = 1
            for directory in directories where !fm.fileExists(atPath: directory.path) {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                count += 1
            }
            return count
        }
    }

    /// Goes through all files, until the end, a cancellation or the loss of the connection.
    mutating func processFiles() async {
        for (index, item) in plan.items.enumerated() {
            if Task.isCancelled {
                wasCancelled = true
                break
            }
            totalLogicalBytes = totalLogicalBytes.saturatingAdd(item.entry.totalSize)
            report?(progress(filesProcessed: index, currentFile: item.relativePath))
            await record(await process(item, index: index), for: item)
            if wasCancelled || connectionLost { break }
        }
        if !wasCancelled { await keepEarlierCopiesOfUnseenFiles() }
        report?(progress(phase: .finalizing, filesProcessed: entries.count))
    }

    // MARK: - One File

    /// Links an unchanged file, and copies any other. If linking fails, the file is copied too.
    private func process(_ item: AFPBackupPlan.Item, index: Int) async -> Outcome {
        if let earlier = item.unchangedCopy {
            if dryRun { return .linked }
            do {
                try await link(earlier, to: item.localURL)
                return .linked
            } catch {
                Self.logger.warning("Hard-link fallback for \(item.relativePath): \(error.localizedDescription)")
            }
        }
        if dryRun { return .wouldCopy }
        let outcome = await copy(item, index: index)
        // A cancelled request can end with any error, for example that the connection is gone.
        if case .failed = outcome, Task.isCancelled { return .cancelled }
        return outcome
    }

    /// The one place that turns an outcome into counts and a record.
    private mutating func record(_ outcome: Outcome, for item: AFPBackupPlan.Item) async {
        switch outcome {
        case .linked:
            filesSkipped += 1
            entries.append(item.record.with(action: .linked))
        case .copied(let bytes):
            filesCopied += 1
            bytesTransferred = bytesTransferred.saturatingAdd(bytes)
            entries.append(item.record.with(action: .copied, bytesTransferred: bytes))
        case .wouldCopy:
            filesCopied += 1
            bytesTransferred = bytesTransferred.saturatingAdd(item.entry.totalSize)
            entries.append(item.record.with(action: .wouldCopy, bytesTransferred: item.entry.totalSize))
        case .cancelled:
            wasCancelled = true
        case .failed(let message):
            errors.append(AFPBackupFileError(relativePath: item.relativePath, message: message))
            if await !keepEarlierCopy(of: item.entry.relativePath, at: item.relativePath) {
                entries.append(item.record.with(action: .error))
            }
            // Is the server still there?
            connectionLost = await !session.isResponding()
        }
    }

    /// Downloads both forks, the Finder info and the dates.
    private func copy(_ item: AFPBackupPlan.Item, index: Int) async -> Outcome {
        let entry = item.entry
        let request = TransferRequest(
            direction: .download(
                remote: RemoteItemReference(
                    connection: connectionID, volumeID: volumeID, parentDirectoryID: entry.parentDirectoryID,
                    nodeID: entry.nodeID == 0 ? nil : entry.nodeID, name: entry.fileName, isDirectory: false
                ),
                localDestination: item.localURL
            ),
            collisionPolicy: .replace,
            metadata: .all,
            expectedByteCount: entry.totalSize
        )
        let before = progress(filesProcessed: index, currentFile: item.relativePath)
        let outcome = await transferService.download(request) { [report] transfer in
            var update = before
            update.bytesTransferred = before.bytesTransferred.saturatingAdd(transfer.bytesTransferred)
            report?(update)
        }
        switch outcome {
        case .succeeded(let dataBytes):
            return .copied(dataBytes.saturatingAdd(entry.rsrcSize))
        case .cancelled:
            return .cancelled
        case .failed(let message), .uncertain(_, let message):
            return .failed(message)
        case .partial(let results):
            let messages = results.compactMap { item -> String? in
                if case .failed(let message) = item.outcome { return message }
                return nil
            }
            return .failed(messages.isEmpty ? "Partial transfer failure" : messages.joined(separator: "; "))
        }
    }

    // MARK: - Earlier Copies

    /// Keeps the earlier copy of a file that could not be read this time. The record keeps the earlier size and
    /// date too, so the next run sees the difference and tries again.
    private mutating func keepEarlierCopy(of remotePath: String, at relativePath: String) async -> Bool {
        guard let previous = plan.previousCopies[remotePath] else { return false }
        if !dryRun {
            do {
                let exists = try await AFPBackupDiskIO.run {
                    var known: [String: Bool] = [:]
                    return previous.exists(knownFolders: &known)
                }
                guard exists else { return false }
                try await link(previous.url, to: folders.content.appendingPathComponent(relativePath, isDirectory: false))
            } catch {
                return false
            }
        }
        var record = previous.record.with(action: .linked)
        record.relativePath = relativePath
        entries.append(record)
        return true
    }

    /// Files in folders that could not be listed, and everything after a lost connection, keep what the earlier
    /// snapshot has.
    private mutating func keepEarlierCopiesOfUnseenFiles() async {
        let recorded = Set(entries.map(\.remotePath))
        var unseen: [(remotePath: String, relativePath: String)] = []
        if connectionLost {
            errors.append(AFPBackupFileError(relativePath: "", message: "The connection to the server was lost."))
            unseen += plan.items.map { ($0.entry.relativePath, $0.relativePath) }
        }
        unseen += plan.unseenCopies
        for file in unseen where !recorded.contains(file.remotePath) {
            if Task.isCancelled {
                wasCancelled = true
                return
            }
            _ = await keepEarlierCopy(of: file.remotePath, at: file.relativePath)
        }
    }

    private func link(_ source: URL, to target: URL) async throws {
        try await AFPBackupDiskIO.run { try AFPBackupEngine.linkOrCopyWithSidecar(from: source, to: target) }
    }

    // MARK: - Progress

    private func progress(
        phase: AFPBackupPhase = .backingUp, filesProcessed: Int, currentFile: String = ""
    ) -> AFPBackupProgress {
        AFPBackupProgress(
            jobID: config.id,
            jobName: config.name,
            phase: phase,
            filesScanned: plan.filesScanned,
            filesProcessed: filesProcessed,
            totalFiles: plan.items.count,
            filesCopied: filesCopied,
            filesSkipped: filesSkipped,
            bytesTransferred: bytesTransferred,
            totalBytesToTransfer: plan.bytesToTransfer,
            currentFile: currentFile
        )
    }
}

// MARK: - Records

private extension AFPBackupFileRecord {
    /// Describes a file as the server lists it, before anything has been done with it.
    init(_ entry: FileEntry, relativePath: String) {
        let info = entry.finderInfo
        let infoHex = info.flatMap { $0.data.count >= 32 ? Data($0.data.prefix(32)).afpLowercaseHexString() : nil }
        func printable(_ code: ClassicMacFormats.FourCharCode?) -> String? {
            guard let code, code.value != 0, !code.description.trimmingASCIIWhitespace().isEmpty else { return nil }
            return code.description.trimmingASCIIWhitespace()
        }
        self.init(
            relativePath: relativePath,
            remotePath: entry.relativePath,
            dataForkLength: entry.dataSize,
            resourceForkLength: entry.rsrcSize,
            modificationTimestamp: entry.serverModificationDate.map { Int64($0.timeIntervalSince1970.rounded()) },
            creationTimestamp: entry.creationDate.map { Int64($0.timeIntervalSince1970.rounded()) },
            finderInfoHex: infoHex,
            fileType: printable(info?.fileType),
            fileCreator: printable(info?.creator),
            action: .error,
            bytesTransferred: 0
        )
    }

    func with(action: AFPBackupEntryAction, bytesTransferred: Int64 = 0) -> AFPBackupFileRecord {
        var record = self
        record.action = action
        record.bytesTransferred = bytesTransferred
        return record
    }
}
