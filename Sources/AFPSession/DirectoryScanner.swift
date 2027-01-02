// DirectoryScanner.swift
// AFPSession
//
// Reusable directory tree scanner for AFP file transfers.
// Scans remote directory hierarchies to build file lists for download.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import AFPProtocol
import Shared
public import ClassicMacFormats
import Utilities

/// Entry in the file tree for download planning
public struct FileEntry: Sendable {
    /// Just the filename
    public let fileName: String

    /// Path components from root to parent directory
    public let dirPath: [String]

    /// Full local destination path
    public let localPath: String

    /// Data fork size
    public let dataSize: Int64

    /// Resource fork size
    public let rsrcSize: Int64

    /// AFP creation date, when returned by `FPEnumerate`.
    public let creationDate: Date?

    /// AFP modification date, when returned by `FPEnumerate`.
    public let modificationDate: Date?

    /// `modificationDate` as the server's own clock counts it (`AFPFileInfo.serverModificationDate`).
    public let serverModificationDate: Date?

    /// 32-byte Classic Mac FinderInfo, when returned by `FPEnumerate`.
    public let finderInfo: FinderInfo?

    /// AFP file node ID, when returned by `FPEnumerate`.
    public let nodeID: UInt32

    /// AFP parent directory ID, when returned by `FPEnumerate`.
    public let parentDirectoryID: UInt32

    /// Total size (data + resource fork)
    public var totalSize: Int64 { dataSize.saturatingAdd(rsrcSize) }

    /// Full relative path from download root (e.g., "Interfaces/AIncludes/ADSP.a")
    public var relativePath: String {
        if dirPath.isEmpty {
            return fileName
        }
        return dirPath.joined(separator: "/") + "/" + fileName
    }

    public init(
        fileName: String,
        dirPath: [String],
        localPath: String,
        dataSize: Int64,
        rsrcSize: Int64,
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        serverModificationDate: Date? = nil,
        finderInfo: FinderInfo? = nil,
        nodeID: UInt32 = 0,
        parentDirectoryID: UInt32 = 2
    ) {
        self.fileName = fileName
        self.dirPath = dirPath
        self.localPath = localPath
        self.dataSize = dataSize
        self.rsrcSize = rsrcSize
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.serverModificationDate = serverModificationDate ?? modificationDate
        self.finderInfo = finderInfo
        self.nodeID = nodeID
        self.parentDirectoryID = parentDirectoryID
    }
}

/// Result of directory tree scan
public struct DirectoryScan: Sendable {
    /// Files found during scan
    public var files: [FileEntry] = []

    /// Local paths for creating directories
    public var directories: [String] = []

    /// The same directories as remote names from the scanned root, parents first.
    /// The root itself is the empty list.
    public var directoryComponents: [[String]] = []

    /// Total bytes across all files
    public var totalBytes: Int64 = 0

    /// Directories that couldn't be accessed
    public var skippedDirs: [String] = []

    /// Number of files found
    public var fileCount: Int { files.count }

    /// Number of directories found
    public var dirCount: Int { directories.count }

    public init() {}
}

/// Progress update during directory scan
public struct ScanProgressUpdate: Sendable {
    /// Number of files found so far
    public let fileCount: Int

    /// Total bytes found so far
    public let totalBytes: Int64

    public init(fileCount: Int, totalBytes: Int64) {
        self.fileCount = fileCount
        self.totalBytes = totalBytes
    }
}

/// Protocol for receiving scan progress updates
public protocol ScanProgressHandler: Sendable {
    /// Called when scan progress is updated
    func handleScanProgress(_ update: ScanProgressUpdate) async
}

/// Closure-based scan progress handler
public struct ClosureScanProgressHandler: ScanProgressHandler {
    private let handler: @Sendable (ScanProgressUpdate) async -> Void

    public init(_ handler: @escaping @Sendable (ScanProgressUpdate) async -> Void) {
        self.handler = handler
    }

    public func handleScanProgress(_ update: ScanProgressUpdate) async {
        await handler(update)
    }
}

/// Scans AFP directory trees for file transfer planning
public enum DirectoryScanner {

    /// The deepest folder that is scanned. Classic Mac paths are far shorter; a server that
    /// reports more is broken or hostile.
    public static let maximumDepth = 64

    /// Scan a directory tree to build a complete file list
    ///
    /// Folders are entered by directory ID, so names containing "/" work and the session's
    /// current directory does not change.
    ///
    /// - Parameters:
    ///   - session: AFP session to use for enumeration
    ///   - remotePath: Path to the remote directory to scan
    ///   - localBasePath: Local base path for destination files
    ///   - progress: Optional progress handler for updates during scan
    /// - Returns: DirectoryScan with all files and directories found
    /// - Throws: The error of a lost connection, or of a root folder that cannot be listed, or
    ///   ``AFPTreeLimit/Exceeded``. A
    ///   folder below it that the server refuses to list goes to ``DirectoryScan/skippedDirs``.
    public static func scan(
        session: AFPSession,
        remotePath: String,
        localBasePath: String,
        skipSystemFolders: Bool = false,
        progress: (any ScanProgressHandler)? = nil
    ) async throws -> DirectoryScan {
        try await scan(
            session: session, remotePath: remotePath, localBasePath: localBasePath,
            skipSystemFolders: skipSystemFolders, limit: AFPTreeLimit(), progress: progress
        )
    }

    static func scan(
        session: AFPSession,
        remotePath: String,
        localBasePath: String,
        skipSystemFolders: Bool = false,
        limit: AFPTreeLimit,
        progress: (any ScanProgressHandler)? = nil
    ) async throws -> DirectoryScan {
        var limit = limit
        var scan = DirectoryScan()
        var visited: Set<UInt32> = []
        try await scanDirectory(
            session: session,
            directoryID: try await session.directoryID(atPath: remotePath),
            localPath: localBasePath,
            currentDirPath: [],
            skipSystemFolders: skipSystemFolders,
            visited: &visited,
            limit: &limit,
            scan: &scan,
            progress: progress
        )
        return scan
    }

    /// Recursively scan a directory tree
    private static func scanDirectory(
        session: AFPSession,
        directoryID: UInt32,
        localPath: String,
        currentDirPath: [String],
        skipSystemFolders: Bool,
        visited: inout Set<UInt32>,
        limit: inout AFPTreeLimit,
        scan: inout DirectoryScan,
        progress: (any ScanProgressHandler)?
    ) async throws {
        try Task.checkCancellation()

        // A folder that contains itself would never end.
        visited.insert(directoryID)

        scan.directories.append(localPath)
        scan.directoryComponents.append(currentDirPath)

        let items = try await session.listDirectory(directoryID: directoryID)
        try limit.count(items: items.count)
        for item in items {
            try Task.checkCancellation()

            if skipSystemFolders && item.isSystemFolder {
                continue
            }

            // Preserve embedded '/' inside Classic Mac HFS filenames (e.g., "Log (12/26/26)")
            // as a single path component via HFS↔POSIX '/'↔':' translation rather than splitting
            // on '/' as a directory separator (*Inside AppleTalk*, 2nd Ed., Ch. 13 pp. 13-14–13-16).
            // ':' separates path elements there, so no name can contain it. A server that sends
            // one must not be able to add a local path level.
            let localItemName = AFPPath(components: [item.name]).localName.replacingScalars { $0 == "/" ? "_" : $0 }
            let itemPath = currentDirPath + [item.name]
            guard !localItemName.isEmpty, localItemName != ".", localItemName != ".." else {
                scan.skippedDirs.append(itemPath.joined(separator: "/"))
                continue
            }
            let localItemPath = localPath.hasSuffix("/") ? localPath + localItemName : localPath + "/" + localItemName
            // All paths stay in memory. A folder also keeps the names of the folders around it.
            try limit.count(path: localItemPath, names: item.isDirectory ? itemPath.count : 0)

            if item.isDirectory {
                guard itemPath.count <= maximumDepth, !visited.contains(item.nodeID) else {
                    scan.skippedDirs.append(itemPath.joined(separator: "/"))
                    continue
                }
                do {
                    try await scanDirectory(
                        session: session,
                        directoryID: item.nodeID,
                        localPath: localItemPath,
                        currentDirPath: itemPath,
                        skipSystemFolders: skipSystemFolders,
                        visited: &visited,
                        limit: &limit,
                        scan: &scan,
                        progress: progress
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as AFPTreeLimit.Exceeded {
                    throw error
                } catch {
                    // Skip a folder that cannot be listed, but not everything after a lost
                    // connection.
                    guard await session.isResponding() else { throw error }
                    scan.skippedDirs.append(itemPath.joined(separator: "/"))
                }
            } else {
                let entry = FileEntry(
                    fileName: item.name,
                    dirPath: currentDirPath,
                    localPath: localItemPath,
                    dataSize: item.dataForkLength,
                    rsrcSize: item.resourceForkLength,
                    creationDate: item.creationDate,
                    modificationDate: item.modificationDate,
                    serverModificationDate: item.serverModificationDate,
                    finderInfo: item.finderInfo,
                    nodeID: item.nodeID,
                    parentDirectoryID: item.parentDirectoryID
                )
                scan.files.append(entry)
                scan.totalBytes = scan.totalBytes.saturatingAdd(entry.totalSize)

                // Report progress
                await progress?.handleScanProgress(ScanProgressUpdate(
                    fileCount: scan.fileCount,
                    totalBytes: scan.totalBytes
                ))
            }
        }
    }
}
