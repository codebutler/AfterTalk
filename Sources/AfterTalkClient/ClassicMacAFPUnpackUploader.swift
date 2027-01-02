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
import ClassicMacFormats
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
/// never overwrites parent folder modification dates. Every item gets `FinderFlags.forNewItem`, so that
/// the Mac's Finder reads its icons and finds a place for it.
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
    ///   - folderName: A folder for everything, instead of that one. Used as it is when `mergesFolders` is set and it exists.
    ///   - mergesFolders: Whether an unpacked folder is added to one of the same name that is already on the server.
    ///     Otherwise it gets a new name. Files never replace others.
    ///   - onProgress: Optional callback `(currentItemName, bytesWrittenSoFar, totalBytes)`.
    public static func upload(
        _ result: ClassicMacUnpackResult,
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        existingLowercasedNames: Set<String>? = nil,
        wrapMultipleRoots: Bool = true,
        folderName: String? = nil,
        mergesFolders: Bool = false,
        onProgress: (@Sendable (String, Int64, Int64) -> Void)? = nil
    ) async throws -> ClassicMacUnpackWriteSummary {
        var run = Run(
            client: client, volumeID: volumeID, mergesFolders: mergesFolders,
            totalBytes: max(1, result.totalBytes), onProgress: onProgress
        )
        guard !result.nodes.isEmpty else { return run.summary(rootNames: []) }

        var target: Folder
        if let existingLowercasedNames, !mergesFolders {
            target = Folder(id: directoryID, usedNames: existingLowercasedNames)
        } else {
            target = try await run.existingFolder(directoryID)
        }

        var rootNames: [String] = []
        if let folderName, let existing = target.takeFolderToMerge(named: folderName) {
            target = try await run.existingFolder(existing.id)
            rootNames = [existing.name]
        } else if folderName != nil || (wrapMultipleRoots && result.nodes.count > 1) {
            // A name that the caller chose is not cut to 31 characters: newer servers allow longer ones.
            let name = folderName
                ?? uniqueRemoteName(base: result.suggestedWrapperFolderName, usedLowercased: &target.usedNames)
            target = Folder(id: try await client.createDirectory(volumeID: volumeID, directoryID: directoryID, name: name))
            run.directoriesCreated += 1
            rootNames = [name]
        }
        let isInNewRoot = !rootNames.isEmpty
        for node in result.nodes {
            let name = try await run.uploadNode(node, into: &target, depth: 0)
            if !isInNewRoot { rootNames.append(name) }
        }
        return run.summary(rootNames: rootNames)
    }

    /// A folder on the server that gets files.
    private struct Folder {
        let id: UInt32
        /// Lowercased names of what is in it. Different names can become the same once they are cut to 31 characters.
        var usedNames: Set<String> = []
        /// The folders that were in it before and that no unpacked folder was added to yet.
        var foldersToMerge: [(id: UInt32, name: String)] = []

        /// Takes the folder of this name out of ``foldersToMerge``. A server on Linux can have one more whose name
        /// differs only in case. The exact name goes first, and the others are no longer a match after that: the next
        /// unpacked folder whose name is the same once it is cut needs a number.
        mutating func takeFolderToMerge(named name: String) -> (id: UInt32, name: String)? {
            let index = foldersToMerge.firstIndex { $0.name == name }
                ?? foldersToMerge.firstIndex { $0.name.lowercased() == name.lowercased() }
            guard let index else { return nil }
            let folder = foldersToMerge[index]
            foldersToMerge.removeAll { $0.name.lowercased() == name.lowercased() }
            return folder
        }
    }

    /// One upload and what it has written so far.
    private struct Run {
        let client: AFPClient
        let volumeID: UInt16
        let mergesFolders: Bool
        let totalBytes: Int64
        let onProgress: (@Sendable (String, Int64, Int64) -> Void)?
        var doneBytes: Int64 = 0
        var filesWritten = 0
        var directoriesCreated = 0
        var dataForkBytes: Int64 = 0
        var resourceForkBytes: Int64 = 0

        func summary(rootNames: [String]) -> ClassicMacUnpackWriteSummary {
            ClassicMacUnpackWriteSummary(
                rootNames: rootNames, filesWritten: filesWritten, directoriesCreated: directoriesCreated,
                dataForkBytes: dataForkBytes, resourceForkBytes: resourceForkBytes
            )
        }

        func existingFolder(_ id: UInt32) async throws -> Folder {
            var folder = Folder(id: id)
            for item in try await client.enumerate(volumeID: volumeID, directoryID: id) {
                folder.usedNames.insert(item.name.lowercased())
                if mergesFolders, item.isDirectory { folder.foldersToMerge.append((item.nodeID, item.name)) }
            }
            return folder
        }

        /// Uploads one unpacked file, or a folder with everything in it. Returns its name on the server.
        mutating func uploadNode(
            _ node: ClassicMacUnpackedNode, into folder: inout Folder, depth: Int
        ) async throws -> String {
            guard depth < maxDirectoryDepth else {
                throw ClassicMacArchiveError.archiveLimitExceeded(
                    "Directory nesting exceeded \(maxDirectoryDepth) levels during AFP upload"
                )
            }
            try Task.checkCancellation()

            switch node {
            case .file(let file):
                let name = uniqueRemoteName(base: file.filename, usedLowercased: &folder.usedNames)
                try await uploadFile(
                    file, remoteName: name, client: client, volumeID: volumeID, directoryID: folder.id,
                    totalBytes: totalBytes, doneBytes: &doneBytes, onProgress: onProgress
                )
                filesWritten += 1
                dataForkBytes += Int64(file.dataFork.count)
                resourceForkBytes += Int64(file.resourceFork.count)
                return name

            case .directory(let directory):
                let wantedName = MacRomanCodec.sanitizeFilename(directory.name, forHFSPlus: false)
                let name: String
                var inner: Folder
                if let existing = folder.takeFolderToMerge(named: wantedName) {
                    name = existing.name
                    inner = try await existingFolder(existing.id)
                } else {
                    name = uniqueRemoteName(base: directory.name, usedLowercased: &folder.usedNames)
                    onProgress?(name, doneBytes, totalBytes)
                    inner = Folder(id: try await client.createDirectory(
                        volumeID: volumeID, directoryID: folder.id, name: name
                    ))
                    directoriesCreated += 1
                }
                for child in directory.children {
                    _ = try await uploadNode(child, into: &inner, depth: depth + 1)
                }

                // Comes last, because writing into a folder changes its modification date.
                if directory.finderInfo != nil || directory.creationDate != nil || directory.modificationDate != nil {
                    try await client.setFileDirParams(
                        volumeID: volumeID,
                        directoryID: folder.id,
                        path: name,
                        finderInfo: directory.finderInfo?.forNewItem,
                        creationDate: directory.creationDate,
                        modificationDate: directory.modificationDate
                    )
                }
                return name
            }
        }
    }

    /// Upload a single ``ClassicMacFile`` (both forks, 32-byte FinderInfo, dates, and lock bits) to AFP.
    /// When that fails or is cancelled, the file is removed again.
    public static func uploadFile(
        _ file: ClassicMacFile,
        remoteName: String,
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        totalBytes: Int64,
        doneBytes: inout Int64,
        onProgress: (@Sendable (String, Int64, Int64) -> Void)? = nil
    ) async throws {
        guard file.dataFork.count <= Int(Int32.max), file.resourceFork.count <= Int(Int32.max) else {
            throw ClassicMacArchiveError.archiveLimitExceeded(
                "File '\(file.filename)' exceeds the AFP 2.x 2 GB fork limit"
            )
        }

        try await client.createFileToFill(volumeID: volumeID, directoryID: directoryID, name: remoteName)
        do {
            try await fillFile(
                file, remoteName: remoteName, client: client, volumeID: volumeID, directoryID: directoryID,
                totalBytes: totalBytes, doneBytes: &doneBytes,
                onProgress: onProgress)
        } catch {
            // Half a file is worse than none.
            await client.removePartialFile(volumeID: volumeID, directoryID: directoryID, name: remoteName)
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

        try await client.setFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            path: remoteName,
            finderInfo: file.finderInfo.forNewItem,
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

    /// Sanitize a single local filename component against path separators, control characters and traversal names.
    public static func safeLocalComponent(_ raw: String) -> String {
        let cleaned = raw.replacingScalars {
            $0 == "/" || $0 == "\\" || $0 == ":" ? "-" : $0.properties.generalCategory == .control ? nil : $0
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
