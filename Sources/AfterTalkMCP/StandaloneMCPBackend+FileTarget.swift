// StandaloneMCPBackend+FileTarget.swift
// AfterTalkMCP
//
// Unified FileTarget operations across live AFP shares, local host files,
// HFS disk images (.dsk/.img/.smi), and Classic Mac archives (.bin/.hqx/.sit),
// covering `afp_ls`, `afp_stat`, `afp_read_file`, `afp_write_file`,
// `afp_transfer`, and `afp_manage_entry`.

#if !os(WASI)
import Foundation
import Logging
public import MCP
import AFPProtocol
import AFPSession
import ClassicMacArchives
import Shared
import ClassicMacFormats
import Utilities

/// Ends the walk through the folders of a server that reports a folder inside itself, or folders without
/// end. No real volume comes near these limits.
private struct AFPTreeWalk {
    private static let maximumFolders = 1_000_000
    /// Files and folders that one call deletes.
    static let maximumItems = 1_000_000
    private var visited: Set<UInt32> = []

    /// Call it before a folder is listed.
    mutating func enter(_ directoryID: UInt32, depth: Int) throws {
        try Task.checkCancellation()
        guard depth <= DirectoryScanner.maximumDepth, visited.count < Self.maximumFolders,
              visited.insert(directoryID).inserted else {
            throw AfterTalkMCPError.operationFailed(
                "The server's folders contain themselves, or are nested too deeply (more than \(DirectoryScanner.maximumDepth) levels)."
            )
        }
    }
}

extension StandaloneMCPBackend {

    // MARK: - Unified FileTarget Operations (AFP, Local, Disk Image, Archive)

    public func listFiles(target: FileTarget, includeHidden: Bool) async throws -> Value {
        switch target {
        case .afp(let sid, let volume, let path):
            try await listServerFolder(sessionID: sid, volume: volume, path: path, includeHidden: includeHidden)
        case .local(let rawPath):
            try listLocalFolder(rawPath, includeHidden: includeHidden)
        case .diskImage(let source, let innerPath):
            try await listDiskImage(source, innerPath: innerPath, includeHidden: includeHidden)
        case .archive(let source, let innerPath):
            try await listArchive(source, innerPath: innerPath)
        }
    }

    private func listServerFolder(sessionID sid: String, volume: String?, path: String, includeHidden: Bool) async throws -> Value {
        let (volName, normPath, result) = try await withAFPVolume(sid, volume: volume) { session, volName in
            let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
            let result = try await self.withRemoteDirectory(session: session, slashPath: normPath) {
                try await session.listDirectory(nil)
            }
            return (volName, normPath, result)
        }
        let filtered = includeHidden ? result.items : result.items.filter { !($0.finderInfo?.finderFlags.contains(FinderFlags(rawValue: 0x4000)) ?? false) && !$0.name.hasPrefix(".") }
        let baseComps = Self.components(of: normPath)
        return .object([
            "kind": .string("afp"),
            "session_id": .string(sid),
            "volume": .string(volName),
            "path": .string(normPath),
            "hfs_path": .string(MCPPathNormalizer.hfsPath(volumeName: volName, components: baseComps, isDirectory: true)),
            "count": .int(filtered.count),
            "entries": .array(filtered.map { Self.encodeAFPFileInfo($0, volumeName: volName, parentComponents: baseComps) }),
        ])
    }

    private func listLocalFolder(_ rawPath: String, includeHidden: Bool) throws -> Value {
        let expanded = try resolveLocalPath(rawPath)
        let url = URL(fileURLWithPath: expanded)
        let contents = try FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: includeHidden ? [] : [.skipsHiddenFiles]
        )
        let entries: [Value] = contents.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { item in
            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            let fi = MetadataPreserver.getFinderInfo(at: item.path)
            let rsrcLen = MetadataPreserver.readResourceFork(at: item.path)?.count ?? 0
            return .object([
                "display_name": .string(item.lastPathComponent),
                "raw_path": .string(item.path),
                "is_directory": .bool(vals?.isDirectory ?? false),
                "data_fork_bytes": .int(vals?.fileSize ?? 0),
                "resource_fork_bytes": .int(rsrcLen),
                "file_type": fi.map { .string($0.fileType.stringValue) } ?? .null,
                "creator": fi.map { .string($0.creator.stringValue) } ?? .null,
            ])
        }
        return .object([
            "kind": .string("local"),
            "path": .string(expanded),
            "count": .int(entries.count),
            "entries": .array(entries),
        ])
    }

    private func listDiskImage(_ source: FileTarget, innerPath: String, includeHidden: Bool) async throws -> Value {
        let volume = try await openDiskImage(target: source)
        let dirID = try volume.directoryID(at: MCPPathNormalizer.normalizeComponents(innerPath, volumeName: volume.volumeName))
        let items = volume.contents(ofDirectoryID: dirID)
        let filtered = includeHidden ? items : items.filter { !$0.finderInfo.finderFlags.contains(FinderFlags(rawValue: 0x4000)) }
        var entries: [Value] = []
        for item in filtered {
            entries.append(.object([
                "display_name": .string(item.name),
                "node_id": .int(Int(item.nodeID)),
                "is_directory": .bool(item.isDirectory),
                "data_fork_bytes": .int(Int(item.dataForkLength)),
                "resource_fork_bytes": .int(Int(item.resourceForkLength)),
                "file_type": .string(item.finderInfo.fileType.stringValue),
                "creator": .string(item.finderInfo.creator.stringValue),
            ]))
        }
        return .object([
            "kind": .string("disk_image"),
            "volume_name": .string(volume.volumeName),
            "path": .string(innerPath),
            "count": .int(entries.count),
            "entries": .array(entries),
        ])
    }

    private func listArchive(_ source: FileTarget, innerPath: String?) async throws -> Value {
        let archiveData = try await loadRawDataFork(target: source)
        if let sit = try? StuffItArchive.parse(archiveData) {
            let folder = innerPath.map { MCPPathNormalizer.normalizeComponents($0) } ?? []
            let matching = sit.entries.filter { $0.pathComponents.starts(with: folder) }
            var entries: [Value] = []
            for e in matching {
                let entryPath = MCPPathNormalizer.slashPath(components: e.pathComponents)
                entries.append(.object([
                    "path": .string(entryPath),
                    "display_name": .string(e.name),
                    "is_directory": .bool(e.isDirectory),
                    "data_fork_bytes": .int(e.dataUncompressedLength),
                    "resource_fork_bytes": .int(e.resourceUncompressedLength),
                    "file_type": .string(e.fileType.stringValue),
                    "creator": .string(e.creator.stringValue),
                ]))
            }
            var listing: [String: Value] = [
                "kind": .string("archive"),
                "format": .string("stuffit"),
                "count": .int(entries.count),
                "entries": .array(entries),
            ]
            if let truncation = sit.truncation {
                listing["warning"] = .string(truncation.localizedDescription)
            }
            return .object(listing)
        }
        let decoded = try decodeSingleFileArchive(archiveData)
        return .object([
            "kind": .string("archive"),
            "format": .string("single_file"),
            "count": .int(1),
            "entries": .array([
                .object([
                    "display_name": .string(decoded.filename),
                    "is_directory": .bool(false),
                    "data_fork_bytes": .int(decoded.dataFork.count),
                    "resource_fork_bytes": .int(decoded.resourceFork.count),
                    "file_type": .string(decoded.fileType.stringValue),
                    "creator": .string(decoded.creator.stringValue),
                ])
            ]),
        ])
    }

    public func statFile(target: FileTarget, includeRecursiveSize: Bool) async throws -> Value {
        switch target {
        case .afp(let sid, let volume, let path):
            return try await withAFPVolume(sid, volume: volume) { session, volName in
                let comps = MCPPathNormalizer.normalizeComponents(path, volumeName: volName)
                guard !comps.isEmpty else {
                    return try await self.statVolume(session, name: volName, includeRecursiveSize: includeRecursiveSize)
                }
                let normPath = MCPPathNormalizer.slashPath(components: comps)
                let info = try await self.withRemoteParent(session: session, slashPath: normPath) { leaf in
                    try await session.getFileInfo(leaf)
                }
                var dict = Self.encodeAFPFileInfo(
                    info, volumeName: volName, parentComponents: Array(comps.dropLast())
                ).objectValue ?? [:]
                if includeRecursiveSize, info.isDirectory {
                    dict["recursive_total_bytes"] = .int(Int(try await self.afpTreeSize(
                        client: await session.afpClient,
                        volumeID: try await Self.requireVolumeID(session),
                        directoryID: info.nodeID
                    )))
                }
                return .object(dict)
            }

        case .local(let rawPath):
            let expanded = try resolveLocalPath(rawPath)
            let attrs = try FileManager.default.attributesOfItem(atPath: expanded)
            let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let fi = MetadataPreserver.getFinderInfo(at: expanded)
            let rsrc = MetadataPreserver.readResourceFork(at: expanded)
            var dict: [String: Value] = [
                "kind": .string("local"),
                "path": .string(expanded),
                "is_directory": .bool(isDir),
                // The size of a folder here is that of its list of names.
                "data_fork_bytes": .int(isDir ? 0 : Int(size)),
                "resource_fork_bytes": .int(rsrc?.count ?? 0),
                "file_type": fi.map { .string($0.fileType.stringValue) } ?? .null,
                "creator": fi.map { .string($0.creator.stringValue) } ?? .null,
            ]
            if isDir, includeRecursiveSize {
                let size = try await Self.localTreeSize(at: expanded, without: configuration.privateLocalPaths)
                dict["recursive_total_bytes"] = .int(Int(clamping: size.bytes))
                if size.isPartial { dict["recursive_total_is_partial"] = .bool(true) }
            }
            return .object(dict)

        case .diskImage(let source, let innerPath):
            let image = try await openDiskImage(target: source)
            let names = MCPPathNormalizer.normalizeComponents(innerPath, volumeName: image.volumeName)
            let item = names.isEmpty ? nil : try image.item(at: names)
            let isFolder = item?.isDirectory ?? true
            var dict: [String: Value] = [
                "display_name": .string(item?.name ?? image.volumeName),
                "node_id": .int(Int(item?.nodeID ?? HFSVolume.rootDirectoryID)),
                "is_directory": .bool(isFolder),
                "data_fork_bytes": .int(Int(item?.dataForkLength ?? 0)),
                "resource_fork_bytes": .int(Int(item?.resourceForkLength ?? 0)),
                "file_type": isFolder ? .null : (item?.finderInfo.fileType.stringValue).map { .string($0) } ?? .null,
                "creator": isFolder ? .null : (item?.finderInfo.creator.stringValue).map { .string($0) } ?? .null,
            ]
            if isFolder, includeRecursiveSize {
                dict["recursive_total_bytes"] = .int(Int(clamping: Self.treeSize(
                    of: item?.nodeID ?? HFSVolume.rootDirectoryID, in: image
                )))
            }
            return .object(dict)

        case .archive:
            let file = try await extractClassicMacFile(target: target)
            return .object([
                "display_name": .string(file.filename),
                "is_directory": .bool(false),
                "data_fork_bytes": .int(file.dataFork.count),
                "resource_fork_bytes": .int(file.resourceFork.count),
                "file_type": .string(file.fileType.stringValue),
                "creator": .string(file.creator.stringValue),
            ])
        }
    }

    public func readFile(
        target: FileTarget,
        fork: String,
        encoding: String,
        offset: Int?,
        length: Int?
    ) async throws -> Value {
        let isResource = fork.lowercased() == "resource"
        let asksForUTF8 = encoding.lowercased() == "utf8"
        let requested = min(2 * 1024 * 1024, max(1, length ?? (256 * 1024)))
        // At least one whole UTF-8 character, which has up to four bytes (RFC 3629, §3).
        let maxInline = asksForUTF8 ? max(4, requested) : requested
        let startOffset = max(0, offset ?? 0)
        var (rawData, total, fileType) = try await readFork(
            of: target, isResource: isResource, offset: startOffset, length: maxInline
        )

        // More than was asked for is needed only when that holds no whole character.
        if rawData.count > requested, MCPArgument.utf8Text(inWindow: rawData.prefix(requested))?.text.isEmpty != true {
            rawData = rawData.prefix(requested)
        }

        let lowerEnc = encoding.lowercased()
        let shouldDecodeText: Bool
        if lowerEnc == "base64" {
            shouldDecodeText = false
        } else if lowerEnc == "macroman" || lowerEnc == "utf8" {
            shouldDecodeText = true
        } else {
            shouldDecodeText = !isResource && (fileType == "TEXT" || Self.looksLikeText(rawData))
        }

        var out: [String: Value] = [
            "fork": .string(isResource ? "resource" : "data"),
            "offset": .int(startOffset),
            "bytes_read": .int(rawData.count),
            "total_bytes": .int(total),
            "file_type": fileType.map { .string($0) } ?? .null,
        ]
        if shouldDecodeText {
            let decoded: String
            var isUTF8 = false
            // Only an unfinished character can be left only at the end of the file. Nothing will finish
            // it, so it is MacRoman.
            if lowerEnc == "utf8", let u = MCPArgument.utf8Text(inWindow: rawData),
               !(u.text.isEmpty && u.unfinishedBytes > 0) {
                decoded = u.text
                isUTF8 = true
                // A character cut off at the end is left for the next read.
                out["bytes_read"] = .int(rawData.count - u.unfinishedBytes)
            } else {
                decoded = MacRomanCodec.decode(rawData) ?? String(decoding: rawData, as: UTF8.self)
            }
            out["encoding"] = .string(isUTF8 ? "utf8" : "macroman")
            out["text"] = .string(Self.withUnixLineEnds(decoded))
        } else {
            out["encoding"] = .string("base64")
            out["base64"] = .string(rawData.base64EncodedString())
        }
        return .object(out)
    }

    /// The largest file that an MCP resource returns. It has no way to ask for the next part, so a larger
    /// file is an error that names the tool that has one.
    static let maxResourceBytes = 8 * 1024 * 1024

    /// The whole data fork of a file, as text when it is text.
    func readWholeFile(_ target: FileTarget) async throws -> (data: Data, text: String?) {
        let (data, total, fileType) = try await readFork(
            of: target, isResource: false, offset: 0, length: Self.maxResourceBytes
        )
        guard data.count == total else {
            throw AfterTalkMCPError.operationFailed(
                "The file has \(total) bytes, and \(data.count) could be read here. "
                    + "Read it in parts with the tool afp_read_file or mac_decode_media, or copy it with afp_transfer."
            )
        }
        let isText = fileType == "TEXT" || Self.looksLikeText(data)
        return (data, isText ? Self.macText(data) : nil)
    }

    /// MacRoman text with the line ends of this computer.
    private static func macText(_ data: Data) -> String {
        withUnixLineEnds(MacRomanCodec.decode(data) ?? String(decoding: data, as: UTF8.self))
    }

    private static func withUnixLineEnds(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// Up to `length` bytes of a fork from `offset` on, with the size of the whole fork.
    private func readFork(
        of target: FileTarget, isResource: Bool, offset startOffset: Int, length maxInline: Int
    ) async throws -> (data: Data, total: Int, fileType: String?) {
        switch target {
        case .afp(let sid, let volume, let path):
            return try await withAFPVolume(sid, volume: volume) { session, volName in
                let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
                return try await self.withRemoteParent(session: session, slashPath: normPath) { leaf in
                    let info = try await session.getFileInfo(leaf)
                    let type = info.finderInfo?.fileType.stringValue
                    let forkLen = isResource ? info.resourceForkLength : info.dataForkLength
                    let remaining = forkLen - Int64(clamping: startOffset)
                    guard remaining > 0 else { return (Data(), Int(clamping: forkLen), type) }
                    let readLen = Int(min(Int64(maxInline), remaining))
                    // `FPRead` offsets are signed 32-bit (Inside AppleTalk, 2nd Ed., ch. 13, FPRead).
                    guard let offset = Int32(exactly: startOffset) else {
                        throw AfterTalkMCPError.invalidArgument("'offset' cannot be larger than \(Int32.max) for an AFP file.")
                    }
                    let fork = try await session.openFork(leaf, resourceFork: isResource, accessMode: .readOnly)
                    let client = await session.afpClient
                    do {
                        let data = try await client.read(forkRefNum: fork, offset: offset, length: Int32(readLen))
                        try? await client.closeFork(fork)
                        return (data, Int(clamping: forkLen), type)
                    } catch {
                        try? await client.closeFork(fork)
                        throw error
                    }
                }
            }

        default:
            let file = try await extractClassicMacFile(target: target)
            let full = isResource ? file.resourceFork : file.dataFork
            return (
                MCPArgument.window(of: full, offset: startOffset, length: maxInline),
                full.count,
                file.finderInfo.fileType.stringValue
            )
        }
    }

    public func writeFile(
        sessionID: String,
        volume: String?,
        path: String,
        content: String,
        encoding: String,
        fileType: String?,
        creator: String?,
        overwrite: Bool,
        createParents: Bool
    ) async throws -> Value {
        let bytes: Data
        switch encoding.lowercased() {
        case "base64":
            guard let decoded = Data(base64Encoded: content) else {
                throw AfterTalkMCPError.invalidArgument("Invalid base64 content.")
            }
            bytes = decoded
        case "utf8":
            bytes = Data(content.utf8)
        default:
            let crText = content.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
            guard let encoded = MacRomanCodec.encode(crText) else {
                let missing = crText.first { MacRomanCodec.encode(String($0)) == nil }.map { " '\($0)'" } ?? ""
                throw AfterTalkMCPError.invalidArgument(
                    "MacRoman, the character set of Western classic Macs, has no character\(missing). "
                        + "Replace it, or pass encoding 'utf8' for a program that reads UTF-8."
                )
            }
            bytes = encoded
        }

        // The type and creator of a new file. An existing file keeps its own.
        var newFileInfo: FinderInfo?
        if fileType != nil || creator != nil || encoding.lowercased() != "base64" {
            var info = FinderInfo()
            info.fileType = .text
            info.creator = .simpleText
            newFileInfo = info
        }
        let newInfo = newFileInfo

        return try await withAFPVolume(sessionID, volume: volume) { session, volName in
            let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
            let written = try await self.withRemoteParent(session: session, slashPath: normPath, createParents: createParents) { leaf in
                try await session.writeDataFork(
                    bytes,
                    to: leaf,
                    type: fileType.flatMap { $0.isEmpty ? nil : ClassicMacFormats.FourCharCode($0) },
                    creator: creator.flatMap { $0.isEmpty ? nil : ClassicMacFormats.FourCharCode($0) },
                    newFileInfo: newInfo,
                    overwrite: overwrite
                )
            }
            return .object([
                "session_id": .string(sessionID),
                "path": .string(normPath),
                "bytes_written": .int(bytes.count),
                "file_type": written.finderInfo.map { .string($0.fileType.stringValue) } ?? .null,
                "creator": written.finderInfo.map { .string($0.creator.stringValue) } ?? .null,
                "resource_fork_bytes": .int(written.resourceForkLength),
            ])
        }
    }

    /// Refuses a local destination that already holds a file, for tools called without `overwrite`.
    static func requireAbsent(_ path: String) throws {
        guard !FileManager.default.fileExists(atPath: path) else {
            throw AfterTalkMCPError.invalidArgument("'\(path)' already exists. Pass overwrite=true to replace it.")
        }
    }

    public func transferFile(
        source: FileTarget,
        destination: FileTarget,
        preserveMetadata: Bool,
        overwrite: Bool,
        createParents: Bool,
        clearHasBeenInited: Bool,
        progress: MCPProgressReporter? = nil
    ) async throws -> Value {
        let directionLabel: String
        switch destination {
        case .afp: directionLabel = "to_afp"
        case .local: directionLabel = "to_local"
        case .diskImage, .archive:
            throw AfterTalkMCPError.invalidArgument("Destination must be 'afp' or 'local'. Use mac_encode_archive to write .bin/.hqx.")
        }

        if case .local(let rawPath) = destination, !overwrite {
            try Self.requireAbsent(try resolveLocalPath(rawPath))
        }

        let transferID = await transferTracker.begin(
            direction: directionLabel,
            source: describeFileTarget(source),
            destination: describeFileTarget(destination),
            totalBytes: 0,
            phase: "extracting"
        )

        do {
            if let progress {
                await progress(0, nil, "Extracting source \(describeFileTarget(source))")
            }

            let downloadBridge: MCPAFPProgressBridge?
            if case .afp = source {
                downloadBridge = MCPAFPProgressBridge(
                    transferID: transferID,
                    phaseLabel: "downloading",
                    tracker: transferTracker,
                    reporter: progress
                )
            } else {
                downloadBridge = nil
            }

            let classicFile = try await extractClassicMacFile(target: source, progressHandler: downloadBridge)
            var finderInfo = preserveMetadata ? classicFile.finderInfo : FinderInfo()
            if clearHasBeenInited && finderInfo.fileType.stringValue == "APPL" {
                finderInfo.finderFlags.remove(.hasBeenInited)
            }
            let item = TransferredFile(
                filename: classicFile.filename,
                dataFork: classicFile.dataFork,
                resourceFork: preserveMetadata ? classicFile.resourceFork : Data(),
                finderInfo: finderInfo,
                keepsMetadata: preserveMetadata,
                isDownloaded: source.isOnServer
            )

            switch destination {
            case .afp(let sid, let volume, let rawPath):
                return try await upload(
                    item,
                    sessionID: sid,
                    volume: volume,
                    rawPath: rawPath,
                    overwrite: overwrite,
                    createParents: createParents,
                    transferID: transferID,
                    progress: progress
                )
            case .local(let rawPath):
                return try await writeLocally(
                    item,
                    rawPath: rawPath,
                    overwrite: overwrite,
                    createParents: createParents,
                    transferID: transferID,
                    progress: progress
                )
            case .diskImage, .archive:
                throw AfterTalkMCPError.invalidArgument("Destination must be 'afp' or 'local'. Use mac_encode_archive to write .bin/.hqx.")
            }
        } catch {
            await transferTracker.fail(transferID: transferID, error: error.localizedDescription)
            throw error
        }
    }

    /// Writes a file to a server, over the one that is there if `overwrite` is set.
    private func upload(
        _ item: TransferredFile,
        sessionID sid: String,
        volume: String?,
        rawPath: String,
        overwrite: Bool,
        createParents: Bool,
        transferID: String,
        progress: MCPProgressReporter?
    ) async throws -> Value {
        // Shown while uploading; the exact path is resolved once the volume is selected.
        let requestedPath = MCPPathNormalizer.slashPath(rawPath, volumeName: volume)
        let displayPath = requestedPath == "/" ? item.filename : requestedPath

        await transferTracker.update(
            transferID: transferID,
            bytesTransferred: 0,
            totalBytes: item.totalBytes,
            phase: "uploading",
            forceNotify: true
        )
        if let progress {
            await progress(0, Double(item.totalBytes), "Uploading \(displayPath) (\(item.totalBytes) bytes)")
        }

        let uploadBridge = MCPAFPProgressBridge(
            transferID: transferID,
            phaseLabel: "uploading",
            tracker: transferTracker,
            reporter: progress
        )

        let payload: Value = try await withAFPVolume(sid, volume: volume) { session, volName in
            // A file name may itself contain "/", so the source's own name stays one component.
            let normPath = MCPPathNormalizer.slashPath(rawPath, volumeName: volName)
            let components = normPath == "/" ? [item.filename] : Self.components(of: normPath)
            let finalPath = MCPPathNormalizer.slashPath(components: components)
            try await self.withRemoteParent(session: session, components: components, createParents: createParents) { leaf in
                let upload: @Sendable (String) async throws -> Void = { name in
                    try await session.upload(
                        item.dataFork,
                        resourceFork: item.resourceFork,
                        finderInfo: item.keepsMetadata ? item.finderInfo : nil,
                        to: name,
                        progress: uploadBridge
                    )
                }
                if overwrite {
                    try await session.replaceFile(leaf, upload: upload)
                } else {
                    try await upload(leaf)
                }
            }
            return .object([
                "transfer_id": .string(transferID),
                "direction": .string("to_afp"),
                "session_id": .string(sid),
                "destination_path": .string(finalPath),
                "data_fork_bytes": .int(item.dataFork.count),
                "resource_fork_bytes": .int(item.resourceFork.count),
                "file_type": .string(item.finderInfo.fileType.stringValue),
                "creator": .string(item.finderInfo.creator.stringValue),
            ])
        }

        await transferTracker.complete(transferID: transferID, finalBytes: item.totalBytes)
        if let progress {
            await progress(Double(item.totalBytes), Double(item.totalBytes), "Completed upload of \(displayPath)")
        }
        return payload
    }

    private func writeLocally(
        _ item: TransferredFile,
        rawPath: String,
        overwrite: Bool,
        createParents: Bool,
        transferID: String,
        progress: MCPProgressReporter?
    ) async throws -> Value {
        let expanded = try resolveLocalPath(rawPath)
        let dstURL = URL(fileURLWithPath: expanded)
        await transferTracker.update(
            transferID: transferID,
            bytesTransferred: 0,
            totalBytes: item.totalBytes,
            phase: "writing_local",
            forceNotify: true
        )
        if createParents {
            try FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        if overwrite {
            try item.dataFork.write(to: dstURL, options: .atomic)
            #if os(Linux)
            // It belongs to the file that was there.
            try MetadataPreserver.removeSidecar(at: expanded)
            #endif
        } else {
            // Checked again: the file may have appeared during the transfer.
            try Self.requireAbsent(expanded)
            try item.dataFork.write(to: dstURL, options: .withoutOverwriting)
        }
        if item.isDownloaded { dstURL.markAsDownloaded() }
        if item.keepsMetadata {
            #if os(macOS)
            if !item.resourceFork.isEmpty {
                let rsrcPath = expanded + "/..namedfork/rsrc"
                try item.resourceFork.write(to: URL(fileURLWithPath: rsrcPath))
            }
            guard MetadataPreserver.setFinderInfo(item.finderInfo, at: expanded) else {
                throw AfterTalkMCPError.operationFailed("Could not save the file type of '\(expanded)'.")
            }
            #elseif os(Linux)
            if !item.resourceFork.isEmpty || item.finderInfo.fileType.value != 0 {
                try MetadataPreserver.writeResourceFork(item.resourceFork, at: expanded, finderInfo: item.finderInfo)
            }
            #endif
        }
        await transferTracker.complete(transferID: transferID, finalBytes: item.totalBytes)
        if let progress {
            await progress(Double(item.totalBytes), Double(item.totalBytes), "Completed transfer to \(expanded)")
        }
        return .object([
            "transfer_id": .string(transferID),
            "direction": .string("to_local"),
            "destination_path": .string(expanded),
            "data_fork_bytes": .int(item.dataFork.count),
            "resource_fork_bytes": .int(item.resourceFork.count),
            "file_type": .string(item.finderInfo.fileType.stringValue),
            "creator": .string(item.finderInfo.creator.stringValue),
        ])
    }

    public func manageEntry(
        sessionID: String,
        action: String,
        path: String,
        destination: String?,
        volume: String?,
        recursive: Bool
    ) async throws -> Value {
        try await withAFPVolume(sessionID, volume: volume) { session, volName in
            let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
            switch action.lowercased() {
            case "mkdir":
                try await self.withRemoteParent(session: session, slashPath: normPath, createParents: true) { leaf in
                    try await session.createDirectory(leaf)
                }
                return .object(["action": .string("mkdir"), "path": .string(normPath), "ok": .bool(true)])

            case "rename", "move":
                guard let dest = destination, !dest.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'destination' is required for \(action).")
                }
                let srcComps = Self.components(of: normPath)
                let normDest: String
                if action.lowercased() == "rename", !dest.contains("/"), !dest.contains(":") {
                    // Only a name, so the item stays in its folder.
                    normDest = MCPPathNormalizer.slashPath(components: srcComps.dropLast() + [dest])
                } else {
                    normDest = MCPPathNormalizer.slashPath(dest, volumeName: volName)
                }
                let dstComps = Self.components(of: normDest)
                if srcComps.dropLast() == dstComps.dropLast(), let sLeaf = srcComps.last, let dLeaf = dstComps.last {
                    try await self.withRemoteParent(session: session, slashPath: normPath) { _ in
                        try await session.rename(from: sLeaf, to: dLeaf)
                    }
                } else {
                    // The server moves the item itself, so nothing can be lost on the way, and dates,
                    // comments and the contents of folders are kept. Look the item up first, so that a
                    // wrong name does not leave new folders behind.
                    let source = try await self.withRemoteParent(session: session, slashPath: normPath) { leaf in
                        _ = try await session.getFileInfo(leaf)
                        return (folder: await session.directoryID, name: leaf)
                    }
                    try await self.withRemoteParent(session: session, slashPath: normDest, createParents: true) { leaf in
                        try await session.move(source.name, from: source.folder, to: await session.directoryID, as: leaf)
                    }
                }
                return .object(["action": .string(action), "from": .string(normPath), "to": .string(normDest), "ok": .bool(true)])

            case "copy":
                guard let dest = destination, !dest.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'destination' is required for copy.")
                }
                let normDest = MCPPathNormalizer.slashPath(dest, volumeName: volName)
                let downloaded = try await self.withRemoteParent(session: session, slashPath: normPath) { leaf in
                    try await session.download(leaf)
                }
                try await self.withRemoteParent(session: session, slashPath: normDest, createParents: true) { leaf in
                    try await session.upload(
                        downloaded.dataFork,
                        resourceFork: downloaded.resourceFork,
                        finderInfo: downloaded.finderInfo,
                        to: leaf
                    )
                }
                return .object(["action": .string("copy"), "from": .string(normPath), "to": .string(normDest), "ok": .bool(true)])

            case "delete":
                try await self.withRemoteParent(session: session, slashPath: normPath) { leaf in
                    guard recursive else { return try await session.delete(leaf) }
                    try await self.deleteAFPTree(
                        client: await session.afpClient,
                        volumeID: try await Self.requireVolumeID(session),
                        parentID: await session.directoryID,
                        item: try await session.getFileInfo(leaf)
                    )
                }
                return .object(["action": .string("delete"), "path": .string(normPath), "recursive": .bool(recursive), "ok": .bool(true)])

            default:
                throw AfterTalkMCPError.invalidArgument("Unknown manage_entry action '\(action)'.")
            }
        }
    }

    // MARK: - Internal FileTarget & AFP Helpers

    /// Largest host file that is read, as large as the largest AFP 2.x fork.
    static let maxLocalFileBytes = Int64(Int32.max)

    /// Reads a host file. Devices and pipes are refused: they can be endless, or never answer, and the
    /// backend serves no one else meanwhile.
    static func readLocalFile(_ path: String) throws -> Data {
        try Data(contentsOf: try readableLocalFile(path))
    }

    /// The file at `path`, when ``readLocalFile(_:)`` would read it.
    static func readableLocalFile(_ path: String) throws -> URL {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw AfterTalkMCPError.invalidArgument("'\(path)' is not a regular file.")
        }
        guard (attributes[.size] as? NSNumber)?.int64Value ?? 0 <= maxLocalFileBytes else {
            throw AfterTalkMCPError.invalidArgument("'\(path)' is larger than 2 GB.")
        }
        return url
    }

    /// The HFS volume in a disk image. A Disk Copy 6 (NDIF) image has its chunk map in the resource fork
    /// (docs/reverse-engineering/08-archives-media.md, section 3.2), so both forks are read.
    private func openDiskImage(target: FileTarget) async throws -> HFSVolume {
        let image = try await extractClassicMacFile(target: target)
        return try HFSVolume.parse(dataFork: image.dataFork, resourceFork: image.resourceFork)
    }

    func loadRawDataFork(target: FileTarget) async throws -> Data {
        switch target {
        case .local(let rawPath):
            let expanded = try resolveLocalPath(rawPath)
            return try Self.readLocalFile(expanded)
        case .afp(let sid, let volume, let path):
            return try await withAFPVolume(sid, volume: volume) { session, volName in
                let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
                return try await self.withRemoteParent(session: session, slashPath: normPath) { leaf in
                    try await session.download(leaf).dataFork
                }
            }
        case .diskImage, .archive:
            return try await extractClassicMacFile(target: target).dataFork
        }
    }

    func extractClassicMacFile(
        target: FileTarget,
        progressHandler: (any ProgressHandler)? = nil
    ) async throws -> ClassicMacFile {
        switch target {
        case .afp(let sid, let volume, let path):
            let dl = try await withAFPVolume(sid, volume: volume) { session, volName in
                let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
                return try await self.withRemoteParent(session: session, slashPath: normPath) { leaf in
                    try await session.download(leaf, progress: progressHandler)
                }
            }
            let fi = dl.finderInfo ?? FinderInfo()
            return ClassicMacFile(
                filename: dl.name,
                fileType: fi.fileType,
                creator: fi.creator,
                finderFlags: fi.finderFlags,
                dataFork: dl.dataFork,
                resourceFork: dl.resourceFork
            )

        case .local(let rawPath):
            let expanded = try resolveLocalMacFile(rawPath)
            let url = URL(fileURLWithPath: expanded)
            let data = try Self.readLocalFile(expanded)
            let rsrc = MetadataPreserver.readResourceFork(at: expanded) ?? Data()
            var fi = MetadataPreserver.getFinderInfo(at: expanded) ?? FinderInfo()
            if fi.fileType.value == 0, !url.pathExtension.isEmpty {
                fi.fileType = FourCharCode.fromExtension(url.pathExtension)
                fi.creator = FourCharCode.simpleText
            }
            return ClassicMacFile(
                filename: url.lastPathComponent,
                fileType: fi.fileType,
                creator: fi.creator,
                finderFlags: fi.finderFlags,
                dataFork: data,
                resourceFork: rsrc
            )

        case .diskImage(let source, let innerPath):
            let vol = try await openDiskImage(target: source)
            let item = try vol.item(at: MCPPathNormalizer.normalizeComponents(innerPath, volumeName: vol.volumeName))
            return try vol.extractFile(item)

        case .archive(let source, let innerPath):
            let archData = try await loadRawDataFork(target: source)
            if let sit = try? StuffItArchive.parse(archData) {
                let entry: StuffItEntry?
                if let p = innerPath, !p.isEmpty, p != "/" {
                    let names = MCPPathNormalizer.normalizeComponents(p)
                    let files = sit.entries.filter { !$0.isDirectory }
                    // A name alone finds a file in any folder, but only when it can't mean another one.
                    let namesakes = files.filter { [$0.name] == names }
                    entry = files.first { $0.pathComponents == names } ?? namesakes.first
                    if namesakes.count > 1, entry?.pathComponents != names {
                        let paths = namesakes.prefix(10).map { $0.pathComponents.joined(separator: "/") }
                        throw AfterTalkMCPError.invalidArgument(
                            "The archive has \(namesakes.count) files named '\(p)'. Give the whole path: \(paths.joined(separator: ", "))."
                        )
                    }
                } else {
                    entry = sit.entries.first { !$0.isDirectory }
                }
                guard let match = entry else {
                    throw AfterTalkMCPError.invalidArgument("Archive entry '\(innerPath ?? "")' not found in StuffIt archive.")
                }
                return try sit.extract(match)
            }
            return try decodeSingleFileArchive(archData)
        }
    }

    func withRemoteDirectory<T>(
        session: AFPSession,
        slashPath: String,
        body: () async throws -> T
    ) async throws -> T {
        try await withRemoteDirectory(session: session, components: Self.components(of: slashPath), body: body)
    }

    /// Runs `body` with the folder at `comps` as the current directory. Each element is one exact AFP
    /// name, which may contain "/".
    private func withRemoteDirectory<T>(
        session: AFPSession,
        components comps: [String],
        body: () async throws -> T
    ) async throws -> T {
        try await session.changeDirectory("/")
        for comp in comps {
            try await session.changeDirectory(named: comp)
        }
        do {
            let value = try await body()
            try? await session.changeDirectory("/")
            return value
        } catch {
            try? await session.changeDirectory("/")
            throw error
        }
    }

    func withRemoteParent<T>(
        session: AFPSession,
        slashPath: String,
        createParents: Bool = false,
        body: (String) async throws -> T
    ) async throws -> T {
        try await withRemoteParent(
            session: session,
            components: Self.components(of: slashPath),
            createParents: createParents,
            body: body
        )
    }

    /// Runs `body` with the parent folder of `comps` as the current directory, passing the last name.
    private func withRemoteParent<T>(
        session: AFPSession,
        components comps: [String],
        createParents: Bool = false,
        body: (String) async throws -> T
    ) async throws -> T {
        guard let leaf = comps.last else {
            throw AfterTalkMCPError.invalidArgument("The path must specify a file or folder name.")
        }
        try await session.changeDirectory("/")
        for comp in comps.dropLast() {
            do {
                try await session.changeDirectory(named: comp)
            } catch {
                if createParents {
                    try await session.createDirectory(comp)
                    try await session.changeDirectory(named: comp)
                } else {
                    try? await session.changeDirectory("/")
                    throw error
                }
            }
        }
        do {
            let value = try await body(leaf)
            try? await session.changeDirectory("/")
            return value
        } catch {
            try? await session.changeDirectory("/")
            throw error
        }
    }

    /// The exact names in a path made by ``MCPPathNormalizer/slashPath(components:)``.
    static func components(of slashPath: String) -> [String] {
        AFPPath.names(inTyped: slashPath)
    }

    private func describeFileTarget(_ target: FileTarget) -> String {
        switch target {
        case .afp(let sid, let vol, let path):
            return "afp://\(sid)/\(vol ?? "")/\(path)"
        case .local(let path):
            return path
        case .diskImage(let src, let path):
            return "\(describeFileTarget(src))::\(path)"
        case .archive(let src, let path):
            return "\(describeFileTarget(src))!\(path ?? "")"
        }
    }

    private func decodeSingleFileArchive(_ data: Data) throws -> ClassicMacFile {
        if let hqx = try? BinHex4.decode(data) { return hqx }
        if let bin = try? MacBinary.decode(data) { return bin }
        throw AfterTalkMCPError.invalidArgument("Data is not a recognized StuffIt (.sit), BinHex 4.0 (.hqx), or MacBinary (.bin) archive.")
    }

    /// Deletes `item` and everything in it. FPDelete removes only empty folders (*Inside AppleTalk, 2nd
    /// Ed.*, ch. 13, FPDelete).
    ///
    /// Folders are addressed by directory ID and never by a joined path, because a Mac name may contain
    /// "/", so a path could name a different, nested item.
    ///
    /// The whole tree is listed first, so that nothing is deleted when it is beyond the limits of ``AFPTreeWalk``.
    private func deleteAFPTree(client: AFPClient, volumeID: UInt16, parentID: UInt32, item: AFPFileInfo) async throws {
        var walk = AFPTreeWalk()
        var found: [(parentID: UInt32, name: String)] = []
        try await listAFPTree(client: client, volumeID: volumeID, parentID: parentID, item: item, depth: 0, walk: &walk, into: &found)
        for entry in found {
            try Task.checkCancellation()
            try await client.delete(volumeID: volumeID, directoryID: entry.parentID, path: entry.name)
        }
    }

    /// Adds `item` and everything in it to `found`, each folder after its content.
    private func listAFPTree(
        client: AFPClient, volumeID: UInt16, parentID: UInt32, item: AFPFileInfo, depth: Int,
        walk: inout AFPTreeWalk, into found: inout [(parentID: UInt32, name: String)]
    ) async throws {
        if item.isDirectory {
            try walk.enter(item.nodeID, depth: depth)
            for child in try await client.enumerate(volumeID: volumeID, directoryID: item.nodeID) {
                try await listAFPTree(
                    client: client, volumeID: volumeID, parentID: item.nodeID, item: child, depth: depth + 1,
                    walk: &walk, into: &found
                )
            }
        }
        guard found.count < AFPTreeWalk.maximumItems else {
            throw AfterTalkMCPError.operationFailed(
                "The folder holds more than \(AFPTreeWalk.maximumItems) items. Nothing was deleted; delete its folders one by one."
            )
        }
        found.append((parentID, item.name))
    }

    /// Bytes in both forks of every file below the folder `directoryID`, addressed as in
    /// ``deleteAFPTree(client:volumeID:parentID:item:)``.
    /// `afp_stat` of a volume itself. Its root folder has no entry in a folder above it.
    private func statVolume(_ session: AFPSession, name volumeName: String, includeRecursiveSize: Bool) async throws -> Value {
        let info = try await session.getVolumeStats()
        var dict: [String: Value] = [
            "display_name": .string(volumeName),
            "raw_path": .string("/"),
            "hfs_path": .string(MCPPathNormalizer.hfsPath(volumeName: volumeName, components: [], isDirectory: true)),
            "node_id": .int(Int(HFSVolume.rootDirectoryID)),
            "is_directory": .bool(true),
            "volume_bytes_total": .int(Int(clamping: info.totalBytes)),
            "volume_bytes_free": .int(Int(clamping: info.freeBytes)),
            "creation_date": info.creationDate.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
            "modification_date": info.modificationDate.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
        ]
        if includeRecursiveSize {
            dict["recursive_total_bytes"] = .int(Int(try await self.afpTreeSize(
                client: await session.afpClient,
                volumeID: try await Self.requireVolumeID(session),
                directoryID: HFSVolume.rootDirectoryID
            )))
        }
        return .object(dict)
    }

    /// The bytes in all forks below a folder of a disk image. A damaged catalog can hold a folder inside itself.
    static func treeSize(of directoryID: UInt32, in image: HFSVolume) -> Int64 {
        var total: Int64 = 0
        var visited: Set<UInt32> = [directoryID]
        var folders = [directoryID]
        while let folder = folders.popLast() {
            for item in image.contents(ofDirectoryID: folder) {
                if item.isDirectory {
                    if visited.insert(item.nodeID).inserted { folders.append(item.nodeID) }
                } else {
                    total = total.saturatingAdd(Int64(item.dataForkLength)).saturatingAdd(Int64(item.resourceForkLength))
                }
            }
        }
        return total
    }

    /// The bytes of all files below a folder of this computer, without following symbolic links.
    /// The size is partial when something in the folder can't be read, or is one of `privatePaths`.
    private static func localTreeSize(at path: String, without privatePaths: [String]) async throws -> (bytes: Int64, isPartial: Bool) {
        // On macOS this size includes the resource fork. Elsewhere that is in a file of its own.
        #if canImport(Darwin)
        let sizeKey = URLResourceKey.totalFileSizeKey
        #else
        let sizeKey = URLResourceKey.fileSizeKey
        #endif
        let keys: [URLResourceKey] = [.isRegularFileKey, sizeKey]
        var isPartial = false
        guard let files = FileManager.default.enumerator(
            at: URL(fileURLWithPath: path), includingPropertiesForKeys: keys,
            errorHandler: { _, _ in
                isPartial = true
                return true
            }
        ) else {
            throw AfterTalkMCPError.operationFailed("The folder can't be read.")
        }
        var total: Int64 = 0
        while let file = files.nextObject() as? URL {
            try Task.checkCancellation()
            // macOS lists the files of /var as /private/var. The private paths were resolved in this same way.
            let resolved = privatePaths.isEmpty ? file.path : file.resolvingSymlinksInPath().path
            guard !privatePaths.contains(where: { HostPath.isPath(resolved, in: $0) }) else {
                isPartial = true
                files.skipDescendants()
                continue
            }
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else {
                isPartial = true
                continue
            }
            guard values.isRegularFile == true else { continue }
            #if canImport(Darwin)
            total = total.saturatingAdd(Int64(values.totalFileSize ?? 0))
            #else
            total = total.saturatingAdd(Int64(values.fileSize ?? 0))
            #endif
        }
        return (total, isPartial)
    }

    private func afpTreeSize(client: AFPClient, volumeID: UInt16, directoryID: UInt32) async throws -> Int64 {
        var walk = AFPTreeWalk()
        return try await afpTreeSize(client: client, volumeID: volumeID, directoryID: directoryID, depth: 0, walk: &walk)
    }

    private func afpTreeSize(
        client: AFPClient, volumeID: UInt16, directoryID: UInt32, depth: Int, walk: inout AFPTreeWalk
    ) async throws -> Int64 {
        try walk.enter(directoryID, depth: depth)
        var total: Int64 = 0
        for item in try await client.enumerate(volumeID: volumeID, directoryID: directoryID) {
            total = total.saturatingAdd(item.isDirectory
                ? try await afpTreeSize(
                    client: client, volumeID: volumeID, directoryID: item.nodeID, depth: depth + 1, walk: &walk
                )
                : item.dataForkLength.saturatingAdd(item.resourceForkLength))
        }
        return total
    }

    private static func requireVolumeID(_ session: AFPSession) async throws -> UInt16 {
        guard let volumeID = await session.currentVolumeID else {
            throw AfterTalkMCPError.operationFailed("No AFP volume is open.")
        }
        return volumeID
    }

    static func encodeAFPFileInfo(_ info: AFPFileInfo, volumeName: String, parentComponents: [String]) -> Value {
        let comps = parentComponents + [info.name]
        return .object([
            "display_name": .string(info.name),
            "raw_path": .string(MCPPathNormalizer.slashPath(components: comps, volumeName: volumeName)),
            "hfs_path": .string(MCPPathNormalizer.hfsPath(volumeName: volumeName, components: comps, isDirectory: info.isDirectory)),
            "node_id": .int(Int(info.nodeID)),
            "is_directory": .bool(info.isDirectory),
            "data_fork_bytes": .int(Int(info.dataForkLength)),
            "resource_fork_bytes": .int(Int(info.resourceForkLength)),
            "file_type": info.finderInfo.map { .string($0.fileType.stringValue) } ?? .null,
            "creator": info.finderInfo.map { .string($0.creator.stringValue) } ?? .null,
            "finder_flags": info.finderInfo.map { .int(Int($0.finderFlags.rawValue)) } ?? .null,
            "is_invisible": .bool(info.finderInfo?.finderFlags.contains(FinderFlags(rawValue: 0x4000)) ?? false),
            "creation_date": info.creationDate.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
            "modification_date": info.modificationDate.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
        ])
    }

    private static func looksLikeText(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        let sample = data.prefix(512)
        var bad = 0
        for b in sample {
            if b == 0 { return false }
            if b < 0x09 || (b > 0x0D && b < 0x20) { bad += 1 }
        }
        return bad * 10 < sample.count
    }
}

/// A file on its way to a server or a local folder.
private struct TransferredFile: Sendable {
    let filename: String
    let dataFork: Data
    let resourceFork: Data
    let finderInfo: FinderInfo
    /// Whether type, creator and resource fork go along. Without them only the data fork is written.
    let keepsMetadata: Bool
    let isDownloaded: Bool

    var totalBytes: Int64 { Int64(dataFork.count + resourceFork.count) }
}
#endif
