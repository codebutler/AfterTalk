// DirectoryScanner.swift
// AFPSession
//
// Reusable directory tree scanner for AFP file transfers.
// Scans remote directory hierarchies to build file lists for download.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import Shared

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

    /// Total size (data + resource fork)
    public var totalSize: Int64 { dataSize + rsrcSize }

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
        rsrcSize: Int64
    ) {
        self.fileName = fileName
        self.dirPath = dirPath
        self.localPath = localPath
        self.dataSize = dataSize
        self.rsrcSize = rsrcSize
    }
}

/// Result of directory tree scan
public struct DirectoryScan: Sendable {
    /// Files found during scan
    public var files: [FileEntry] = []

    /// Local paths for creating directories
    public var directories: [String] = []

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

    /// Scan a directory tree to build a complete file list
    /// - Parameters:
    ///   - session: AFP session to use for enumeration
    ///   - remotePath: Path to the remote directory to scan
    ///   - localBasePath: Local base path for destination files
    ///   - progress: Optional progress handler for updates during scan
    /// - Returns: DirectoryScan with all files and directories found
    public static func scan(
        session: AFPSession,
        remotePath: String,
        localBasePath: String,
        progress: (any ScanProgressHandler)? = nil
    ) async throws -> DirectoryScan {
        var scan = DirectoryScan()

        // Remember current path to restore later
        let originalPath = await session.getCurrentPath()

        do {
            try await scanDirectory(
                session: session,
                remotePath: remotePath,
                localPath: localBasePath,
                currentDirPath: [],
                scan: &scan,
                progress: progress
            )
        } catch {
            // Try to restore original path
            try? await session.changeDirectory(originalPath)
            throw error
        }

        // Restore original path
        try? await session.changeDirectory(originalPath)

        return scan
    }

    /// Recursively scan a directory tree
    private static func scanDirectory(
        session: AFPSession,
        remotePath: String,
        localPath: String,
        currentDirPath: [String],
        scan: inout DirectoryScan,
        progress: (any ScanProgressHandler)?
    ) async throws {
        // Record this directory
        scan.directories.append(localPath)

        // Navigate into directory
        try await session.changeDirectory(remotePath)

        do {
            let result = try await session.listDirectory()

            for item in result.items {
                let localItemName = AFPPath(item.name).localName
                let localItemPath = localPath.hasSuffix("/") ? localPath + localItemName : localPath + "/" + localItemName

                if item.isDirectory {
                    do {
                        try await scanDirectory(
                            session: session,
                            remotePath: item.name,
                            localPath: localItemPath,
                            currentDirPath: currentDirPath + [item.name],
                            scan: &scan,
                            progress: progress
                        )
                    } catch {
                        // Skip inaccessible directories
                        let fullPath = (currentDirPath + [item.name]).joined(separator: "/")
                        scan.skippedDirs.append(fullPath)
                    }
                } else {
                    let entry = FileEntry(
                        fileName: item.name,
                        dirPath: currentDirPath,
                        localPath: localItemPath,
                        dataSize: item.dataForkLength,
                        rsrcSize: item.resourceForkLength
                    )
                    scan.files.append(entry)
                    scan.totalBytes += entry.totalSize

                    // Report progress
                    await progress?.handleScanProgress(ScanProgressUpdate(
                        fileCount: scan.fileCount,
                        totalBytes: scan.totalBytes
                    ))
                }
            }

            // Navigate back up after successful scan
            try await session.changeDirectory("..")
        } catch {
            // Ensure we navigate back up even on error
            try? await session.changeDirectory("..")
            throw error
        }
    }
}
