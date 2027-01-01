// ClassicMacAFPUnpackUploader.swift
// AfterTalkClient
//
// Shared AFP and local-disk writers for recursive ``ClassicMacUnpackResult`` trees.
// Used identically by AfterTalkGUI (Platinum Finder), AfterTalkCLI (`aft afp unpack`),
// and AfterTalkMCP (`mac_unpack_archive`) so fork/FinderInfo/timestamp preservation
// lives in one single shared library (WASI/Linux/macOS safe).

#if os(WASI)
import FoundationEssentials
#else
public import Foundation
#endif
public import AFPProtocol
public import ClassicMacArchives
import Utilities

/// Summary returned after uploading a ``ClassicMacUnpackResult`` tree to an AFP volume
/// or extracting it to a local directory.
public struct ClassicMacUnpackWriteSummary: Equatable, Sendable {
    /// Top-level file or folder names created in the destination directory.
    public let rootNames: [String]
    /// Number of Classic Mac files written (with both data and resource forks).
    public let filesWritten: Int
    /// Number of directories created (including any multi-root wrapper folder).
    public let directoriesCreated: Int
    /// Cumulative data fork bytes written across all files.
    public let dataForkBytes: Int64
    /// Cumulative resource fork bytes written across all files.
    public let resourceForkBytes: Int64

    /// Total payload bytes written (`dataForkBytes + resourceForkBytes`).
    public var totalBytes: Int64 {
        dataForkBytes + resourceForkBytes
    }

    /// Initialize an unpack write summary.
    public init(
        rootNames: [String],
        filesWritten: Int,
        directoriesCreated: Int,
        dataForkBytes: Int64,
        resourceForkBytes: Int64
    ) {
        self.rootNames = rootNames
        self.filesWritten = filesWritten
        self.directoriesCreated = directoriesCreated
        self.dataForkBytes = dataForkBytes
        self.resourceForkBytes = resourceForkBytes
    }
}

/// Shared AFP uploader for ``ClassicMacUnpackResult`` trees.
///
/// Writes every file's data fork, resource fork, 32-byte `FinderInfo` (`FInfo`+`FXInfo`),
/// protection attributes (`writeInhibit`/`renameInhibit`/`deleteInhibit`), and creation/modification
/// dates via standard AFP 2.x/3.x commands (`FPCreateFile`, `FPOpenFork`, `FPWrite`, `FPFlushFork`,
/// `FPCloseFork`, `FPSetFileDirParms`; *Inside AppleTalk, 2nd Ed.* Ch. 13). Directory `FinderInfo`
/// and timestamps are restored **deepest-first after all children are written** so child creation
/// never overwrites parent folder modification dates.
public enum ClassicMacAFPUnpackUploader {
    /// Maximum directory recursion depth enforced while uploading an unpacked tree.
    private static let maxDirectoryDepth = 64

    /// Upload a recursively unpacked ``ClassicMacUnpackResult`` tree directly into `directoryID`
    /// on an open AFP volume.
    ///
    /// - Parameters:
    ///   - result: Unpacked tree emitted by ``ClassicMacUnpacker/unpack(dataFork:resourceFork:filename:options:)``.
    ///   - client: Authenticated ``AFPClient`` with `volumeID` already open.
    ///   - volumeID: Open AFP volume ID (`FPOpenVol`).
    ///   - directoryID: Destination AFP directory CNID (e.g., `2` for volume root).
    ///   - existingLowercasedNames: Optional set of already-existing lowercased item names in
    ///     `directoryID` to avoid name collisions; if `nil`, the directory is enumerated automatically.
    ///   - wrapMultipleRoots: When `true` and `result.nodes.count > 1`, wraps all top-level nodes
    ///     inside a fresh folder named from ``ClassicMacUnpackResult/suggestedWrapperFolderName``.
    ///   - clearHasBeenInitedOnAPPL: When `true`, clears `FinderFlags.hasBeenInited` on `'APPL'`
    ///     files so Classic Mac Finder automatically re-registers their `BNDL` icons on next open.
    ///   - onProgress: Optional callback `(currentItemName, bytesWrittenSoFar, totalBytes)`.
    public static func upload(
        _ result: ClassicMacUnpackResult,
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        existingLowercasedNames: Set<String>? = nil,
        wrapMultipleRoots: Bool = true,
        clearHasBeenInitedOnAPPL: Bool = false,
        onProgress: (@Sendable (String, Int64, Int64) -> Void)? = nil
    ) async throws -> ClassicMacUnpackWriteSummary {
        guard !result.nodes.isEmpty else {
            return ClassicMacUnpackWriteSummary(
                rootNames: [],
                filesWritten: 0,
                directoriesCreated: 0,
                dataForkBytes: 0,
                resourceForkBytes: 0
            )
        }

        var usedRootNames: Set<String>
        if let provided = existingLowercasedNames {
            usedRootNames = provided
        } else {
            let existing = (try? await client.enumerate(volumeID: volumeID, directoryID: directoryID)) ?? []
            usedRootNames = Set(existing.map { $0.name.lowercased() })
        }

        let totalBytes = max(Int64(1), result.totalBytes)
        var doneBytes: Int64 = 0
        var filesWritten = 0
        var directoriesCreated = 0
        var dataBytesWritten: Int64 = 0
        var rsrcBytesWritten: Int64 = 0

        let targetDirID: UInt32
        var targetUsedNames: Set<String>
        var createdRootNames: [String] = []

        if wrapMultipleRoots && result.nodes.count > 1 {
            let wrapperName = uniqueRemoteName(
                base: result.suggestedWrapperFolderName,
                usedLowercased: &usedRootNames
            )
            targetDirID = try await client.createDirectory(
                volumeID: volumeID,
                directoryID: directoryID,
                name: wrapperName
            )
            directoriesCreated += 1
            createdRootNames.append(wrapperName)
            targetUsedNames = []
        } else {
            targetDirID = directoryID
            targetUsedNames = usedRootNames
        }

        let isWrapped = (targetDirID != directoryID)

        for node in result.nodes {
            try Task.checkCancellation()
            let topName = try await uploadNode(
                node,
                client: client,
                volumeID: volumeID,
                directoryID: targetDirID,
                usedNames: &targetUsedNames,
                depth: 0,
                clearHasBeenInitedOnAPPL: clearHasBeenInitedOnAPPL,
                totalBytes: totalBytes,
                doneBytes: &doneBytes,
                filesWritten: &filesWritten,
                directoriesCreated: &directoriesCreated,
                dataBytesWritten: &dataBytesWritten,
                rsrcBytesWritten: &rsrcBytesWritten,
                onProgress: onProgress
            )
            if !isWrapped {
                createdRootNames.append(topName)
            }
        }

        return ClassicMacUnpackWriteSummary(
            rootNames: createdRootNames,
            filesWritten: filesWritten,
            directoriesCreated: directoriesCreated,
            dataForkBytes: dataBytesWritten,
            resourceForkBytes: rsrcBytesWritten
        )
    }

    /// Recursively upload one unpacked node (file or directory) into `directoryID`.
    private static func uploadNode(
        _ node: ClassicMacUnpackedNode,
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        usedNames: inout Set<String>,
        depth: Int,
        clearHasBeenInitedOnAPPL: Bool,
        totalBytes: Int64,
        doneBytes: inout Int64,
        filesWritten: inout Int,
        directoriesCreated: inout Int,
        dataBytesWritten: inout Int64,
        rsrcBytesWritten: inout Int64,
        onProgress: (@Sendable (String, Int64, Int64) -> Void)?
    ) async throws -> String {
        guard depth < maxDirectoryDepth else {
            throw ClassicMacArchiveError.archiveLimitExceeded(
                "Directory nesting exceeded \(maxDirectoryDepth) levels during AFP upload"
            )
        }
        try Task.checkCancellation()

        switch node {
        case .file(let file):
            let remoteName = uniqueRemoteName(base: file.filename, usedLowercased: &usedNames)
            try await uploadFile(
                file,
                remoteName: remoteName,
                client: client,
                volumeID: volumeID,
                directoryID: directoryID,
                clearHasBeenInitedOnAPPL: clearHasBeenInitedOnAPPL,
                totalBytes: totalBytes,
                doneBytes: &doneBytes,
                onProgress: onProgress
            )
            filesWritten += 1
            dataBytesWritten += Int64(file.dataFork.count)
            rsrcBytesWritten += Int64(file.resourceFork.count)
            return remoteName

        case .directory(let dir):
            let remoteDirName = uniqueRemoteName(base: dir.name, usedLowercased: &usedNames)
            onProgress?(remoteDirName, doneBytes, totalBytes)
            let newDirID = try await client.createDirectory(
                volumeID: volumeID,
                directoryID: directoryID,
                name: remoteDirName
            )
            directoriesCreated += 1

            var childUsed: Set<String> = []
            for child in dir.children {
                _ = try await uploadNode(
                    child,
                    client: client,
                    volumeID: volumeID,
                    directoryID: newDirID,
                    usedNames: &childUsed,
                    depth: depth + 1,
                    clearHasBeenInitedOnAPPL: clearHasBeenInitedOnAPPL,
                    totalBytes: totalBytes,
                    doneBytes: &doneBytes,
                    filesWritten: &filesWritten,
                    directoriesCreated: &directoriesCreated,
                    dataBytesWritten: &dataBytesWritten,
                    rsrcBytesWritten: &rsrcBytesWritten,
                    onProgress: onProgress
                )
            }

            // Restore directory FinderInfo and timestamps AFTER writing all children so child
            // creation does not overwrite the directory's original modification date.
            if dir.finderInfo != nil || dir.creationDate != nil || dir.modificationDate != nil {
                try await client.setFileDirParams(
                    volumeID: volumeID,
                    directoryID: directoryID,
                    path: remoteDirName,
                    finderInfo: dir.finderInfo,
                    creationDate: dir.creationDate,
                    modificationDate: dir.modificationDate
                )
            }
            return remoteDirName
        }
    }

    /// Upload a single ``ClassicMacFile`` (both forks, 32-byte FinderInfo, dates, and lock bits) to AFP.
    private static func uploadFile(
        _ file: ClassicMacFile,
        remoteName: String,
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        clearHasBeenInitedOnAPPL: Bool,
        totalBytes: Int64,
        doneBytes: inout Int64,
        onProgress: (@Sendable (String, Int64, Int64) -> Void)?
    ) async throws {
        guard file.dataFork.count <= Int(Int32.max), file.resourceFork.count <= Int(Int32.max) else {
            throw ClassicMacArchiveError.archiveLimitExceeded(
                "File '\(file.filename)' exceeds the AFP 2.x 2 GB fork limit"
            )
        }

        try await client.createFile(volumeID: volumeID, directoryID: directoryID, name: remoteName)
        do {
            try await fillFile(
                file, remoteName: remoteName, client: client, volumeID: volumeID, directoryID: directoryID,
                clearHasBeenInitedOnAPPL: clearHasBeenInitedOnAPPL, totalBytes: totalBytes, doneBytes: &doneBytes,
                onProgress: onProgress)
        } catch {
            // Half a file is worse than none. A cancelled task can't send requests, so another one does.
            await Task {
                try? await client.delete(volumeID: volumeID, directoryID: directoryID, path: remoteName)
            }.value
            throw error
        }
    }

    /// Writes both forks, then the Finder info, dates and lock bits of a file that was just created.
    private static func fillFile(
        _ file: ClassicMacFile,
        remoteName: String,
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        clearHasBeenInitedOnAPPL: Bool,
        totalBytes: Int64,
        doneBytes: inout Int64,
        onProgress: (@Sendable (String, Int64, Int64) -> Void)?
    ) async throws {
        let chunkSize = max(1, await client.maximumWriteSize)

        // Write data fork first, then resource fork, respecting AFP server maximum write quantum.
        for (isResourceFork, forkData) in [(false, file.dataFork), (true, file.resourceFork)] where !forkData.isEmpty {
            let forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: directoryID,
                path: remoteName,
                resourceFork: isResourceFork,
                accessMode: .write
            )
            do {
                var offset = 0
                while offset < forkData.count {
                    try Task.checkCancellation()
                    let end = min(offset + chunkSize, forkData.count)
                    let chunk = forkData.subdata(in: offset..<end)
                    // FPWrite returns the offset just past the last byte that the server took
                    // (*Inside AppleTalk, 2nd Ed.*, Ch. 13). It may take less than was sent.
                    let written = Int(try await client.write(
                        forkRefNum: forkRef, offset: Int32(offset), data: chunk
                    ))
                    guard written > offset, written <= end else {
                        throw TransferError.prematureEndOfFile(
                            expected: Int64(forkData.count), received: Int64(written)
                        )
                    }
                    doneBytes += Int64(written - offset)
                    offset = written
                    onProgress?(remoteName, doneBytes, totalBytes)
                }
                try await client.flushFork(forkRef)
                try? await client.closeFork(forkRef)
            } catch {
                await Task { try? await client.closeFork(forkRef) }.value
                throw error
            }
        }

        var fi = file.finderInfo
        if clearHasBeenInitedOnAPPL && fi.fileType.stringValue == "APPL" {
            fi.finderFlags.remove(.hasBeenInited)
        }

        try await client.setFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            path: remoteName,
            finderInfo: fi,
            creationDate: file.creationDate,
            modificationDate: file.modificationDate
        )

        if file.isProtected {
            let lockBits: AFPFileInfo.FileAttributes = [.writeInhibit, .renameInhibit, .deleteInhibit]
            try await client.setAttributes(
                volumeID: volumeID,
                directoryID: directoryID,
                path: remoteName,
                isDirectory: false,
                attributes: lockBits,
                set: true
            )
        }
    }

    /// Generate a collision-free Classic Mac HFS filename (<= 31 MacRoman characters) within a folder.
    public static func uniqueRemoteName(base: String, usedLowercased: inout Set<String>) -> String {
        let sanitized = MacRomanCodec.sanitizeFilename(base, forHFSPlus: false)
        if !usedLowercased.contains(sanitized.lowercased()) {
            usedLowercased.insert(sanitized.lowercased())
            return sanitized
        }
        var n = 2
        while n < 10_000 {
            let suffix = " \(n)"
            let trimmed = String(sanitized.prefix(max(1, 31 - suffix.count)))
            let candidate = trimmed + suffix
            if !usedLowercased.contains(candidate.lowercased()) {
                usedLowercased.insert(candidate.lowercased())
                return candidate
            }
            n += 1
        }
        let fallback = "File \(usedLowercased.count + 1)"
        usedLowercased.insert(fallback.lowercased())
        return fallback
    }
}

#if !os(WASI)
/// Shared local filesystem writer for ``ClassicMacUnpackResult`` trees on macOS and Linux.
///
/// Enforces canonical-root path-escape protection, writes both data and resource forks (macOS
/// `..namedfork/rsrc` + `com.apple.FinderInfo` xattr; Linux RFC 1740 AppleDouble `._<name>`),
/// and restores directory `FinderInfo` and creation/modification timestamps deepest-first after
/// all descendants are written.
public enum ClassicMacLocalUnpackWriter {
    /// Extract a ``ClassicMacUnpackResult`` tree into `destinationDirectory`.
    ///
    /// Items that are already there stay as they are. An unpacked item with the same name gets a
    /// number, for example `Read Me 2`.
    ///
    /// - Parameter isDownloaded: Whether the archive came from a server. Its files then get the mark of a download
    ///   (see `URL.markAsDownloaded()`).
    public static func write(
        _ result: ClassicMacUnpackResult,
        to destinationDirectory: URL,
        wrapMultipleRoots: Bool = true,
        isDownloaded: Bool = false
    ) throws -> ClassicMacUnpackWriteSummary {
        guard !result.nodes.isEmpty else {
            return ClassicMacUnpackWriteSummary(
                rootNames: [],
                filesWritten: 0,
                directoriesCreated: 0,
                dataForkBytes: 0,
                resourceForkBytes: 0
            )
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let canonicalParent = destinationDirectory.standardizedFileURL.resolvingSymlinksInPath().path

        var filesWritten = 0
        var directoriesCreated = 0
        var dataBytes: Int64 = 0
        var rsrcBytes: Int64 = 0
        var rootNames: [String] = []

        let extractionRoot: URL
        let isWrapped: Bool
        if wrapMultipleRoots && result.nodes.count > 1 {
            let folderName = safeLocalComponent(result.suggestedWrapperFolderName)
            extractionRoot = try resolveSafeURL(
                canonicalRootPath: canonicalParent,
                parentURL: destinationDirectory,
                componentName: folderName,
                isDirectory: true
            )
            try fm.createDirectory(at: extractionRoot, withIntermediateDirectories: true)
            directoriesCreated += 1
            rootNames.append(folderName)
            isWrapped = true
        } else {
            extractionRoot = destinationDirectory
            isWrapped = false
        }

        let canonicalRoot = extractionRoot.standardizedFileURL.resolvingSymlinksInPath().path
        // An unpacked item gets a new name rather than replace something that is already there.
        var usedAtRoot = try lowercasedNames(in: extractionRoot)

        for node in result.nodes {
            let writtenName = try writeNode(
                node,
                parentURL: extractionRoot,
                canonicalRootPath: canonicalRoot,
                usedNames: &usedAtRoot,
                isDownloaded: isDownloaded,
                filesWritten: &filesWritten,
                directoriesCreated: &directoriesCreated,
                dataBytes: &dataBytes,
                rsrcBytes: &rsrcBytes
            )
            if !isWrapped {
                rootNames.append(writtenName)
            }
        }

        return ClassicMacUnpackWriteSummary(
            rootNames: rootNames,
            filesWritten: filesWritten,
            directoriesCreated: directoriesCreated,
            dataForkBytes: dataBytes,
            resourceForkBytes: rsrcBytes
        )
    }

    private static func writeNode(
        _ node: ClassicMacUnpackedNode,
        parentURL: URL,
        canonicalRootPath: String,
        usedNames: inout Set<String>,
        isDownloaded: Bool,
        filesWritten: inout Int,
        directoriesCreated: inout Int,
        dataBytes: inout Int64,
        rsrcBytes: inout Int64
    ) throws -> String {
        let fm = FileManager.default
        switch node {
        case .file(let file):
            let name = uniqueLocalName(
                base: safeLocalComponent(file.filename), usedLowercased: &usedNames, isFile: true
            )
            let url = try resolveSafeURL(
                canonicalRootPath: canonicalRootPath,
                parentURL: parentURL,
                componentName: name,
                isDirectory: false
            )
            try writeClassicMacFile(file, to: url)
            if isDownloaded { url.markAsDownloaded() }
            filesWritten += 1
            dataBytes += Int64(file.dataFork.count)
            rsrcBytes += Int64(file.resourceFork.count)
            return name

        case .directory(let dir):
            let name = uniqueLocalName(base: safeLocalComponent(dir.name), usedLowercased: &usedNames)
            let url = try resolveSafeURL(
                canonicalRootPath: canonicalRootPath,
                parentURL: parentURL,
                componentName: name,
                isDirectory: true
            )
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            directoriesCreated += 1

            var childUsed: Set<String> = []
            for child in dir.children {
                _ = try writeNode(
                    child,
                    parentURL: url,
                    canonicalRootPath: canonicalRootPath,
                    usedNames: &childUsed,
                    isDownloaded: isDownloaded,
                    filesWritten: &filesWritten,
                    directoriesCreated: &directoriesCreated,
                    dataBytes: &dataBytes,
                    rsrcBytes: &rsrcBytes
                )
            }

            // Restore folder FinderInfo and timestamps AFTER writing all children.
            applyDirectoryMetadata(
                at: url,
                finderInfo: dir.finderInfo,
                creationDate: dir.creationDate,
                modificationDate: dir.modificationDate
            )
            return name
        }
    }

    /// Write a single ``ClassicMacFile`` to `url` with full resource fork, 32-byte FinderInfo, and dates.
    public static func writeClassicMacFile(_ file: ClassicMacFile, to url: URL) throws {
        try file.dataFork.write(to: url, options: .atomic)
        let fi = file.finderInfo
        #if os(macOS)
        if !file.resourceFork.isEmpty {
            let rsrcURL = URL(fileURLWithPath: url.path + "/..namedfork/rsrc")
            // Without its resource fork a classic application has no code, so a failure must show.
            try file.resourceFork.write(to: rsrcURL)
        }
        if fi.data.contains(where: { $0 != 0 }), !MetadataPreserver.setFinderInfo(fi, at: url.path) {
            throw TransferError.metadataFailed("could not save the file type of \(url.lastPathComponent)")
        }
        #else
        if !file.resourceFork.isEmpty {
            try MetadataPreserver.writeResourceFork(file.resourceFork, at: url.path, finderInfo: fi)
        } else if fi.data.contains(where: { $0 != 0 }), !MetadataPreserver.setFinderInfo(fi, at: url.path) {
            throw TransferError.metadataFailed("could not save the file type of \(url.lastPathComponent)")
        }
        #endif

        var attrs: [FileAttributeKey: Any] = [:]
        if let created = file.creationDate { attrs[.creationDate] = created }
        if let modified = file.modificationDate { attrs[.modificationDate] = modified }
        if !attrs.isEmpty {
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: url.path)
        }
    }

    private static func applyDirectoryMetadata(
        at url: URL,
        finderInfo: FinderInfo?,
        creationDate: Date?,
        modificationDate: Date?
    ) {
        if let fi = finderInfo, fi.data.contains(where: { $0 != 0 }) {
            MetadataPreserver.setFinderInfo(fi, at: url.path)
        }
        var attrs: [FileAttributeKey: Any] = [:]
        if let created = creationDate { attrs[.creationDate] = created }
        if let modified = modificationDate { attrs[.modificationDate] = modified }
        if !attrs.isEmpty {
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: url.path)
        }
    }

    /// Sanitize a single local filename component against path separators and traversal names.
    public static func safeLocalComponent(_ raw: String) -> String {
        let cleaned = raw.replacingScalars {
            $0 == "/" || $0 == "\\" || $0 == ":" ? "-" : $0 == "\0" ? nil : $0
        }
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "Untitled"
        }
        return cleaned
    }

    /// Lowercased names of everything in `directory`, for ``uniqueLocalName(base:usedLowercased:)``.
    public static func lowercasedNames(in directory: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path).map { $0.lowercased() })
    }

    /// `base`, or `base 2`, `base 3`, ... when that name is taken. The result is added to `usedLowercased`.
    ///
    /// - Parameter isFile: Whether the item is a file. Except on macOS, its resource fork and Finder info go to an
    ///   AppleDouble file (`._name`, RFC 1740 Appendix B), so a name whose `._` file exists is taken too, and
    ///   that file's name is added as well.
    public static func uniqueLocalName(
        base: String, usedLowercased: inout Set<String>, isFile: Bool = false
    ) -> String {
        func isTaken(_ name: String) -> Bool {
            let key = name.lowercased()
            #if !canImport(Darwin)
            if isFile, usedLowercased.contains("._" + key) { return true }
            #endif
            return usedLowercased.contains(key)
        }
        // The names are finite, and every candidate has its own number, so this always ends.
        var candidate = base
        var number = 1
        while isTaken(candidate) {
            number += 1
            candidate = "\(base) \(number)"
        }
        usedLowercased.insert(candidate.lowercased())
        #if !canImport(Darwin)
        // A later item of the archive could have the name of this one's metadata file.
        if isFile { usedLowercased.insert("._" + candidate.lowercased()) }
        #endif
        return candidate
    }

    /// The place of `componentName` in `parentURL`, which must exist, or an error when that is a link
    /// or outside `canonicalRootPath`.
    ///
    /// The folder's path is resolved and not the new item's: on macOS Foundation shortens
    /// `/private/var` to `/var` only for a path that exists, so an item still to be written looked as if
    /// it were outside its folder.
    private static func resolveSafeURL(
        canonicalRootPath: String,
        parentURL: URL,
        componentName: String,
        isDirectory: Bool
    ) throws -> URL {
        guard !componentName.isEmpty,
              componentName != ".",
              componentName != "..",
              !componentName.containsASCII(anyOf: "/\\\0") else {
            throw ClassicMacArchiveError.corruptedStructure("Unsafe local path component '\(componentName)'")
        }
        let candidate = parentURL.appendingPathComponent(componentName, isDirectory: isDirectory)
        let resolvedParent = parentURL.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"
        guard !candidate.isSymbolicLinkItself,
              resolvedParent == canonicalRootPath || resolvedParent.hasPrefix(prefix) else {
            throw ClassicMacArchiveError.corruptedStructure("Path '\(componentName)' escapes extraction root")
        }
        return candidate
    }
}
#endif
